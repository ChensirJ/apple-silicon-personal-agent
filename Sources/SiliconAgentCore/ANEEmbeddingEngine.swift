import Foundation
import CoreML
import NaturalLanguage
import Accelerate

/// NPU (Apple Neural Engine) 语义向量化引擎
/// 1. 优先加载本地静态 Shape 量化的 Core ML `.mlpackage`（强制 computeUnits = .cpuAndNeuralEngine）
/// 2. 若尚未转换外部模型，自动平滑回退到 Apple NaturalLanguage + 确定性字符/词元哈希投影 (384 维 L2 归一化)
public final class ANEEmbeddingEngine: @unchecked Sendable {
    public static let dimension = 384

    private let coreMLModel: MLModel?
    private let nlWordEmbeddingEN: NLEmbedding?
    private let nlWordEmbeddingZH: NLEmbedding?

    public var isUsingCoreMLANE: Bool {
        coreMLModel != nil
    }

    public init(coreMLModelURL: URL? = nil) {
        if let url = coreMLModelURL, FileManager.default.fileExists(atPath: url.path) {
            let config = MLModelConfiguration()
            // 强制优先跑在 Apple Neural Engine (ANE) + CPU，避免抢占 GPU 算力
            config.computeUnits = .cpuAndNeuralEngine
            let compiledURL = (try? MLModel.compileModel(at: url)) ?? url
            self.coreMLModel = try? MLModel(contentsOf: compiledURL, configuration: config)
        } else {
            self.coreMLModel = nil
        }

        self.nlWordEmbeddingEN = NLEmbedding.wordEmbedding(for: .english)
        self.nlWordEmbeddingZH = NLEmbedding.wordEmbedding(for: .simplifiedChinese)
    }

    /// 将文本转换为 384 维 L2 归一化语义向量
    public func embed(text: String) -> [Float] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [Float](repeating: 0, count: Self.dimension)
        }

        if let model = coreMLModel, let aneVector = runCoreMLModel(model, text: trimmed) {
            return Self.normalize(aneVector)
        }

        return fallbackHybridEmbed(trimmed)
    }

    /// 如果加载了自定义导出的 BGE/MiniLM CoreML 模型（静态 Shape: [1, 128]），走 ANE 推理
    private func runCoreMLModel(_ model: MLModel, text: String) -> [Float]? {
        let seqLen = 128
        guard let inputIds = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
              let attentionMask = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
            return nil
        }

        // 轻量确定性 token 映射（若使用完整 WordPiece 词表可替换为 vocab.txt 查找）
        let scalars = Array(text.unicodeScalars.prefix(seqLen - 2))
        inputIds[0] = 101 // [CLS]
        attentionMask[0] = 1
        for i in 0..<scalars.count {
            let tokenID = Int32((scalars[i].value % 21000) + 1000)
            inputIds[i + 1] = NSNumber(value: tokenID)
            attentionMask[i + 1] = 1
        }
        inputIds[scalars.count + 1] = 102 // [SEP]
        attentionMask[scalars.count + 1] = 1
        for i in (scalars.count + 2)..<seqLen {
            inputIds[i] = 0
            attentionMask[i] = 0
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputIds),
            "attention_mask": MLFeatureValue(multiArray: attentionMask)
        ]),
              let output = try? model.prediction(from: provider) else {
            return nil
        }

        for name in output.featureNames {
            if let multiArray = output.featureValue(for: name)?.multiArrayValue,
               multiArray.count >= Self.dimension {
                var result = [Float](repeating: 0, count: Self.dimension)
                for i in 0..<Self.dimension {
                    result[i] = multiArray[i].floatValue
                }
                return result
            }
        }
        return nil
    }

    /// 零依赖高召回混合语义嵌入：结合 Apple NaturalLanguage 词向量 + 中英文 n-gram 特征哈希
    private func fallbackHybridEmbed(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: Self.dimension)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text

        var tokenCount: Float = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = String(text[range]).lowercased()
            guard !token.isEmpty else { return true }
            tokenCount += 1

            // 1. 尝试 Apple 原生词向量（覆盖中英文语义近义词）
            if let nlVec = nlWordEmbeddingEN?.vector(for: token) ?? nlWordEmbeddingZH?.vector(for: token) {
                let limit = min(nlVec.count, Self.dimension)
                for i in 0..<limit {
                    vector[i] += Float(nlVec[i]) * 1.5
                }
            }

            // 2. 确定性多哈希投影（保证代码标识符、端口、IP、中文专有名词精确召回）
            let h1 = Self.fnv1a(token, seed: 2166136261)
            let h2 = Self.fnv1a(token, seed: 3735928559)
            let idx1 = Int(h1 % UInt64(Self.dimension))
            let idx2 = Int(h2 % UInt64(Self.dimension))
            let sign1: Float = (h1 & 1) == 0 ? 1.0 : -1.0
            let sign2: Float = (h2 & 1) == 0 ? 1.0 : -1.0
            vector[idx1] += sign1
            vector[idx2] += sign2 * 0.7

            // 3. 中文字符 bigram 注入（增强中文子串模糊语义召回）
            let chars = Array(token)
            if chars.count >= 2 {
                for i in 0..<(chars.count - 1) {
                    let bigram = String([chars[i], chars[i + 1]])
                    let bh = Self.fnv1a(bigram, seed: 1469598103934665603)
                    let bIdx = Int(bh % UInt64(Self.dimension))
                    vector[bIdx] += ((bh & 1) == 0 ? 0.5 : -0.5)
                }
            }
            return true
        }

        if tokenCount == 0 {
            return vector
        }
        return Self.normalize(vector)
    }

    public static func normalize(_ vector: [Float]) -> [Float] {
        var normSq: Float = 0
        vDSP_svesq(vector, 1, &normSq, vDSP_Length(vector.count))
        let norm = sqrt(normSq)
        guard norm > 1e-8 else { return vector }
        var scale = 1.0 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
    }

    /// 使用 Accelerate vDSP 硬件 SIMD 计算归一化向量的余弦相似度
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }

    private static func fnv1a(_ str: String, seed: UInt64) -> UInt64 {
        var hash = seed
        for byte in str.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }
}
