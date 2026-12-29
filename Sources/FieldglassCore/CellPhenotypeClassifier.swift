import Foundation

// MARK: - Interactive Cell Phenotype Classifier (Pure-Swift Random Forest)
//
// Lightweight, deterministic, zero-dependency Random Forest classifier over extracted
// `MaskObjectStat` features (morphology, per-channel fluorescence intensities, and spot counts).
// Designed for interactive active learning: label 10–20 example cells across 2+ classes in
// Cell Counter (Masks) mode, predict all remaining cells in < 30 ms, inspect out-of-bag accuracy
// and top driving features, jump straight to the most uncertain cells to refine the boundary,
// and save portable `.fgclassifier.json` models to apply across FOV 2…80 by matching feature names.

public struct CellPhenotypePrediction: Sendable, Equatable {
    public let cellID: UInt32
    public let predictedClass: Int
    /// Maximum posterior class probability in `[0, 1]`.
    public let confidence: Double
    /// Normalized uncertainty in `[0, 1]` (`1 - confidence`; higher = more ambiguous boundary cell).
    public let uncertainty: Double
    /// Posterior probabilities keyed by class index (`1...8`).
    public let classProbabilities: [Int: Double]

    public init(
        cellID: UInt32,
        predictedClass: Int,
        confidence: Double,
        uncertainty: Double,
        classProbabilities: [Int: Double]
    ) {
        self.cellID = cellID
        self.predictedClass = predictedClass
        self.confidence = confidence
        self.uncertainty = uncertainty
        self.classProbabilities = classProbabilities
    }
}

public struct CellPhenotypeFeatureImportance: Codable, Sendable, Equatable {
    public let name: String
    /// Normalized impurity-reduction importance summing to `1.0` across all features.
    public let importance: Double

    public init(name: String, importance: Double) {
        self.name = name
        self.importance = importance
    }
}

/// Flat value-type CART decision tree node for stack-safe, portable JSON model serialization.
public struct PhenotypeTreeNode: Codable, Sendable, Equatable {
    public let featureIndex: Int        // -1 for leaf
    public let threshold: Double
    public let leftIndex: Int           // flat array index (-1 for leaf)
    public let rightIndex: Int          // flat array index (-1 for leaf)
    public let leafProbs: [Double]?     // length == trainedClasses.count

    public init(
        featureIndex: Int,
        threshold: Double,
        leftIndex: Int,
        rightIndex: Int,
        leafProbs: [Double]?
    ) {
        self.featureIndex = featureIndex
        self.threshold = threshold
        self.leftIndex = leftIndex
        self.rightIndex = rightIndex
        self.leafProbs = leafProbs
    }

    public static func leaf(_ probs: [Double]) -> PhenotypeTreeNode {
        PhenotypeTreeNode(
            featureIndex: -1,
            threshold: 0,
            leftIndex: -1,
            rightIndex: -1,
            leafProbs: probs
        )
    }
}

/// Portable, human-inspectable `.fgclassifier.json` Random Forest phenotype model.
public struct TrainedCellPhenotypeModel: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let createdAt: String
    public let featureNames: [String]
    public let trainedClasses: [Int]
    public let classNames: [Int: String]
    public let trainingCount: Int
    public let oobAccuracy: Double?
    public let topFeatures: [CellPhenotypeFeatureImportance]
    public let trees: [[PhenotypeTreeNode]]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, createdAt, featureNames, trainedClasses
        case classNames, trainingCount, oobAccuracy, topFeatures, trees
    }

    public init(
        schemaVersion: Int = TrainedCellPhenotypeModel.currentSchemaVersion,
        createdAt: String = ISO8601DateFormatter().string(from: Date()),
        featureNames: [String],
        trainedClasses: [Int],
        classNames: [Int: String] = [:],
        trainingCount: Int,
        oobAccuracy: Double?,
        topFeatures: [CellPhenotypeFeatureImportance],
        trees: [[PhenotypeTreeNode]]
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.featureNames = featureNames
        self.trainedClasses = trainedClasses
        self.classNames = classNames
        self.trainingCount = trainingCount
        self.oobAccuracy = oobAccuracy
        self.topFeatures = topFeatures
        self.trees = trees
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        featureNames = try c.decode([String].self, forKey: .featureNames)
        trainedClasses = try c.decode([Int].self, forKey: .trainedClasses)
        if c.contains(.classNames), try !c.decodeNil(forKey: .classNames) {
            if let rawMap = try? c.decode([String: String].self, forKey: .classNames) {
                var parsed: [Int: String] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (k, v) in rawMap {
                    if let cls = Int(k) {
                        parsed[cls] = v
                    }
                }
                classNames = parsed
            } else {
                classNames = try c.decode([Int: String].self, forKey: .classNames)
            }
        } else {
            classNames = [:]
        }
        trainingCount = try c.decode(Int.self, forKey: .trainingCount)
        let rawOOB = try c.decodeIfPresent(Double.self, forKey: .oobAccuracy)
        oobAccuracy = rawOOB.flatMap { $0.isFinite ? $0 : nil }
        topFeatures = try c.decodeIfPresent([CellPhenotypeFeatureImportance].self, forKey: .topFeatures) ?? []
        trees = try c.decode([[PhenotypeTreeNode]].self, forKey: .trees)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(featureNames, forKey: .featureNames)
        try c.encode(trainedClasses, forKey: .trainedClasses)
        let stringKeyedClassNames = Dictionary(uniqueKeysWithValues: classNames.map { (String($0.key), $0.value) })
        try c.encode(stringKeyedClassNames, forKey: .classNames)
        try c.encode(trainingCount, forKey: .trainingCount)
        if let oob = oobAccuracy, oob.isFinite {
            try c.encode(oob, forKey: .oobAccuracy)
        }
        try c.encode(topFeatures, forKey: .topFeatures)
        try c.encode(trees, forKey: .trees)
    }

    /// Saves the model as pretty-printed, key-sorted portable `.fgclassifier.json`.
    public func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Loads a `.fgclassifier.json` model from disk.
    public static func load(from url: URL) throws -> TrainedCellPhenotypeModel {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(TrainedCellPhenotypeModel.self, from: data)
    }
}

public struct CellPhenotypeClassificationResult: Sendable, Equatable {
    /// Predictions keyed by `cellID` for every unlabeled object (plus optional diagnostics).
    public let predictionsByCellID: [UInt32: CellPhenotypePrediction]
    /// Unlabeled cell IDs sorted from most uncertain (highest `uncertainty`) to most confident.
    public let uncertainCellOrder: [UInt32]
    /// Number of manually labeled training cells used.
    public let trainingCount: Int
    /// Distinct class indices present in the training set (sorted).
    public let trainedClasses: [Int]
    /// Out-of-bag classification accuracy in `[0, 1]` when enough bootstrap samples exist (`nil` if unavailable).
    public let oobAccuracy: Double?
    /// Top driving features ranked by normalized Gini impurity decrease.
    public let topFeatures: [CellPhenotypeFeatureImportance]
    public let elapsedMs: Double
    /// Portable trained Random Forest model that produced these predictions (can be saved as `.fgclassifier.json`).
    public let trainedModel: TrainedCellPhenotypeModel?

    public init(
        predictionsByCellID: [UInt32: CellPhenotypePrediction],
        uncertainCellOrder: [UInt32],
        trainingCount: Int,
        trainedClasses: [Int],
        oobAccuracy: Double?,
        topFeatures: [CellPhenotypeFeatureImportance],
        elapsedMs: Double,
        trainedModel: TrainedCellPhenotypeModel? = nil
    ) {
        self.predictionsByCellID = predictionsByCellID
        self.uncertainCellOrder = uncertainCellOrder
        self.trainingCount = trainingCount
        self.trainedClasses = trainedClasses
        self.oobAccuracy = oobAccuracy
        self.topFeatures = topFeatures
        self.elapsedMs = elapsedMs
        self.trainedModel = trainedModel
    }
}

public enum CellPhenotypeClassifierError: LocalizedError, Equatable, Sendable {
    case insufficientClasses(found: Int)
    case insufficientExamplesPerClass(classID: Int, count: Int)
    case noUnlabeledObjects
    case incompatibleFeatures(missingFeatures: [String])

    public var errorDescription: String? {
        switch self {
        case .insufficientClasses(let found):
            return found == 0
                ? "Label at least 2 example cells in 2 different classes first (click cells on the canvas in Masks mode)."
                : "Label examples in at least 2 different classes before predicting (currently only 1 class labeled)."
        case .insufficientExamplesPerClass(let classID, let count):
            return "Class \(classID) has only \(count) labeled cell — label at least 2 cells per class for reliable prediction."
        case .noUnlabeledObjects:
            return "All visible cells are already manually labeled."
        case .incompatibleFeatures(let missingFeatures):
            if missingFeatures.isEmpty {
                return "This classifier model is incompatible with the current image's channels or features."
            }
            let preview = missingFeatures.prefix(3).joined(separator: ", ")
            let more = missingFeatures.count > 3 ? " (+\(missingFeatures.count - 3) more)" : ""
            return "Classifier is incompatible with this image — missing key features: \(preview)\(more)."
        }
    }
}

public enum CellPhenotypeClassifier {

    // Deterministic SplitMix64 PRNG so predictions & OOB estimates are 100% reproducible.
    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(upperBound: Int) -> Int {
            guard upperBound > 1 else { return 0 }
            return Int(nextUInt64() % UInt64(upperBound))
        }
    }

    private static let channelMetricSuffixes: [String] = [
        " Mean",
        " SD",
        " Median",
        " IntDen",
        " Spots"
    ]

    /// Extracts a consistent numeric feature table for all objects in `summary`.
    public static func extractFeatureMatrix(
        from summary: MaskStatsSummary
    ) -> (featureNames: [String], vectors: [[Double]]) {
        let chLabels = summary.channelLabels
        let chCount = chLabels.count
        let includeSpots = summary.objects.contains { ($0.spotCount ?? 0) > 0 }

        var names: [String] = [
            "Area",
            "Perimeter",
            "Circularity",
            "BBox Width",
            "BBox Height",
            "Aspect Ratio"
        ]
        if includeSpots {
            names.append("Total Spots")
        }
        for i in 0..<chCount {
            let lbl = chLabels[i].isEmpty ? "Ch\(i + 1)" : chLabels[i]
            names.append("\(lbl) Mean")
            names.append("\(lbl) SD")
            names.append("\(lbl) Median")
            names.append("\(lbl) IntDen")
            if includeSpots {
                names.append("\(lbl) Spots")
            }
        }

        var vectors: [[Double]] = []
        vectors.reserveCapacity(summary.objects.count)
        let expectedLen = names.count

        for obj in summary.objects {
            var v: [Double] = []
            v.reserveCapacity(expectedLen)
            let area = Double(max(1, obj.areaPx))
            let bw = max(1.0, Double(obj.bbox.width))
            let bh = max(1.0, Double(obj.bbox.height))
            let aspect = max(bw, bh) / max(1.0, min(bw, bh))
            v.append(log1p(area))
            v.append(obj.perimeterPx.isFinite ? obj.perimeterPx : 0)
            v.append(obj.circularity.isFinite ? obj.circularity : 0)
            v.append(bw)
            v.append(bh)
            v.append(aspect)
            if includeSpots {
                v.append(Double(obj.spotCount ?? 0))
            }
            for i in 0..<chCount {
                if i < obj.channels.count {
                    let c = obj.channels[i]
                    v.append(c.mean.isFinite ? c.mean : 0)
                    v.append(c.stdDev.isFinite ? c.stdDev : 0)
                    v.append(c.median.isFinite ? c.median : 0)
                    v.append(c.intDen.isFinite ? log1p(max(0, c.intDen)) : 0)
                    if includeSpots {
                        v.append(Double(c.spotCount ?? 0))
                    }
                } else {
                    v.append(0); v.append(0); v.append(0); v.append(0)
                    if includeSpots { v.append(0) }
                }
            }
            vectors.append(v)
        }
        return (names, vectors)
    }

    /// Trains a deterministic, portable Random Forest model on `manualLabels` (`cellID -> class 1...8`).
    public static func train(
        summary: MaskStatsSummary,
        manualLabels: [UInt32: Int],
        classNames: [Int: String] = [:],
        treeCount: Int = 64,
        maxDepth: Int = 8,
        minSamplesLeaf: Int = 1,
        seed: UInt64 = 0xF1E1D61A55000001
    ) throws -> TrainedCellPhenotypeModel {
        let (featureNames, vectors) = extractFeatureMatrix(from: summary)
        let numFeatures = featureNames.count

        var trainIndices: [Int] = []
        var trainRawClasses: [Int] = []
        var countByClass: [Int: Int] = [:]

        for (idx, obj) in summary.objects.enumerated() {
            if let cls = manualLabels[obj.id], (1...8).contains(cls) {
                trainIndices.append(idx)
                trainRawClasses.append(cls)
                countByClass[cls, default: 0] += 1
            }
        }

        let trainedClasses = countByClass.keys.sorted()
        guard trainedClasses.count >= 2 else {
            throw CellPhenotypeClassifierError.insufficientClasses(found: trainedClasses.count)
        }
        for cls in trainedClasses {
            let cnt = countByClass[cls] ?? 0
            if cnt < 2 {
                throw CellPhenotypeClassifierError.insufficientExamplesPerClass(classID: cls, count: cnt)
            }
        }

        let numClasses = trainedClasses.count
        var classToSlot: [Int: Int] = [:]
        for (slot, cls) in trainedClasses.enumerated() {
            classToSlot[cls] = slot
        }

        let nTrain = trainIndices.count
        let trainX: [[Double]] = trainIndices.map { vectors[$0] }
        let trainY: [Int] = trainRawClasses.map { classToSlot[$0]! }

        // Inverse-frequency class weights so a rare phenotype (e.g. 3 mitotic vs 15 interphase) is never drowned out.
        var classWeights = [Double](repeating: 1.0, count: numClasses)
        for slot in 0..<numClasses {
            let cls = trainedClasses[slot]
            let cnt = Double(max(1, countByClass[cls] ?? 1))
            classWeights[slot] = Double(nTrain) / (Double(numClasses) * cnt)
        }

        let safeTrees = max(16, min(160, treeCount))
        let mTry = max(1, Int(sqrt(Double(max(1, numFeatures))).rounded()))
        var rng = SplitMix64(seed: seed ^ UInt64(nTrain &* 31 &+ numClasses))
        var featureImportances = [Double](repeating: 0.0, count: numFeatures)

        var oobVoteSums = Array(repeating: [Double](repeating: 0.0, count: numClasses), count: nTrain)
        var oobVoteCounts = [Int](repeating: 0, count: nTrain)

        var trees: [[PhenotypeTreeNode]] = []
        trees.reserveCapacity(safeTrees)

        for _ in 0..<safeTrees {
            var sampleIndices = [Int]()
            sampleIndices.reserveCapacity(nTrain)
            var inBag = [Bool](repeating: false, count: nTrain)

            // Guarantee each class has >= 1 representation in the bootstrap draw for small N (e.g. 2–5/class),
            // then fill the rest via standard uniform bootstrap sampling.
            for slot in 0..<numClasses {
                let members = (0..<nTrain).filter { trainY[$0] == slot }
                if !members.isEmpty {
                    let picked = members[rng.nextInt(upperBound: members.count)]
                    sampleIndices.append(picked)
                    inBag[picked] = true
                }
            }
            while sampleIndices.count < nTrain {
                let picked = rng.nextInt(upperBound: nTrain)
                sampleIndices.append(picked)
                inBag[picked] = true
            }

            var treeNodes: [PhenotypeTreeNode] = []
            treeNodes.reserveCapacity(max(1, nTrain * 2))
            _ = buildTree(
                sampleIndices: sampleIndices,
                trainX: trainX,
                trainY: trainY,
                classWeights: classWeights,
                numClasses: numClasses,
                numFeatures: numFeatures,
                mTry: mTry,
                depth: 0,
                maxDepth: maxDepth,
                minSamplesLeaf: max(1, minSamplesLeaf),
                rng: &rng,
                importances: &featureImportances,
                nodes: &treeNodes
            )
            trees.append(treeNodes)

            for i in 0..<nTrain where !inBag[i] {
                let probs = predictTree(treeNodes, features: trainX[i])
                if probs.count == numClasses {
                    for c in 0..<numClasses {
                        oobVoteSums[i][c] += probs[c]
                    }
                    oobVoteCounts[i] += 1
                }
            }
        }

        // Compute Out-Of-Bag (OOB) accuracy across training cells that had >= 1 out-of-bag tree.
        var oobTotal = 0
        var oobCorrect = 0
        for i in 0..<nTrain where oobVoteCounts[i] > 0 {
            oobTotal += 1
            var bestC = 0
            var bestP = -1.0
            for c in 0..<numClasses {
                if oobVoteSums[i][c] > bestP {
                    bestP = oobVoteSums[i][c]
                    bestC = c
                }
            }
            if bestC == trainY[i] { oobCorrect += 1 }
        }
        let oobAccuracy: Double? = oobTotal >= 2 ? Double(oobCorrect) / Double(oobTotal) : nil

        // Normalize feature importances.
        let impSum = featureImportances.reduce(0.0, +)
        let rankedFeatures: [CellPhenotypeFeatureImportance] = (0..<numFeatures)
            .map { i in
                CellPhenotypeFeatureImportance(
                    name: featureNames[i],
                    importance: impSum > 1e-12 ? featureImportances[i] / impSum : 0.0
                )
            }
            .filter { $0.importance > 1e-4 }
            .sorted { $0.importance > $1.importance }

        var storedClassNames: [Int: String] = [:]
        for cls in trainedClasses {
            if let name = classNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                storedClassNames[cls] = name
            }
        }

        return TrainedCellPhenotypeModel(
            schemaVersion: TrainedCellPhenotypeModel.currentSchemaVersion,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            featureNames: featureNames,
            trainedClasses: trainedClasses,
            classNames: storedClassNames,
            trainingCount: nTrain,
            oobAccuracy: oobAccuracy,
            topFeatures: Array(rankedFeatures.prefix(5)),
            trees: trees
        )
    }

    /// Describes a class-name mismatch between a portable classifier and the current project's custom class names.
    public struct ClassNameConflict: Equatable, Sendable {
        public let classID: Int
        public let localName: String
        public let modelName: String

        public init(classID: Int, localName: String, modelName: String) {
            self.classID = classID
            self.localName = localName
            self.modelName = modelName
        }
    }

    /// Describes a split-node feature that matched via wavelength-only fallback rather than exact/normalized name.
    public struct WavelengthChannelMatch: Equatable, Sendable {
        public let modelChannel: String
        public let targetChannel: String
        public let wavelengthNm: Int

        public init(modelChannel: String, targetChannel: String, wavelengthNm: Int) {
            self.modelChannel = modelChannel
            self.targetChannel = targetChannel
            self.wavelengthNm = wavelengthNm
        }
    }

    /// Pre-flight feature compatibility report for applying a `TrainedCellPhenotypeModel` to a target FOV.
    public struct ModelCompatibilityReport: Equatable, Sendable {
        public let requiredFeatures: [String]
        public let missingRequiredFeatures: [String]
        public let wavelengthFallbackChannels: [WavelengthChannelMatch]
        public let markerMismatchDetails: [String]

        public var isCompatible: Bool { missingRequiredFeatures.isEmpty }
    }

    /// Returns any class IDs predicted by `model` whose custom local name in `localClassNames` differs
    /// biologically (case-insensitively) from `model.classNames`.
    public static func detectClassNameConflicts(
        model: TrainedCellPhenotypeModel,
        localClassNames: [Int: String],
        defaultClassNames: [Int: String] = [:]
    ) -> [ClassNameConflict] {
        var conflicts: [ClassNameConflict] = []
        for cls in model.trainedClasses.sorted() {
            guard let rawModel = model.classNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawModel.isEmpty,
                  let rawLocal = localClassNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawLocal.isEmpty else {
                continue
            }
            let isDefaultLocal = (rawLocal == defaultClassNames[cls])
                || (rawLocal.lowercased() == "class \(cls)")
            if isDefaultLocal { continue }
            if rawLocal.caseInsensitiveCompare(rawModel) != .orderedSame {
                conflicts.append(ClassNameConflict(classID: cls, localName: rawLocal, modelName: rawModel))
            }
        }
        return conflicts
    }

    /// Inspects feature compatibility of `model` against `summary` before running inference.
    /// Every feature actually referenced by any decision-tree split node must resolve — missing split features
    /// are NEVER silently substituted with zero, and distinct biological markers at the same wavelength are never cross-matched.
    public static func inspectCompatibility(
        using model: TrainedCellPhenotypeModel,
        summary: MaskStatsSummary,
        allowWavelengthFallback: Bool = true
    ) -> ModelCompatibilityReport {
        let (targetFeatureNames, _) = extractFeatureMatrix(from: summary)
        let usedIndices = referencedSplitFeatureIndices(in: model)
        let importanceOrder = Dictionary(
            uniqueKeysWithValues: model.topFeatures.enumerated().map { ($0.element.name, $0.offset) }
        )
        let orderedRequiredIndices = usedIndices.sorted { lhs, rhs in
            let lName = model.featureNames[lhs]
            let rName = model.featureNames[rhs]
            let lRank = importanceOrder[lName] ?? Int.max
            let rRank = importanceOrder[rName] ?? Int.max
            if lRank != rRank { return lRank < rRank }
            return lhs < rhs
        }
        let requiredFeatures = orderedRequiredIndices.map { model.featureNames[$0] }

        if targetFeatureNames == model.featureNames {
            return ModelCompatibilityReport(
                requiredFeatures: requiredFeatures,
                missingRequiredFeatures: [],
                wavelengthFallbackChannels: [],
                markerMismatchDetails: []
            )
        }

        let mapping = mapModelFeaturesDetailed(
            model.featureNames,
            toTargetFeatures: targetFeatureNames,
            allowWavelengthFallback: allowWavelengthFallback
        )
        var missing: [String] = []
        var fallbackByPair = Set<String>()
        var fallbackChannels: [WavelengthChannelMatch] = []
        var mismatchSet = Set<String>()
        var mismatchDetails: [String] = []

        for mIdx in orderedRequiredIndices {
            let mName = model.featureNames[mIdx]
            if mapping.columnMap[mIdx] == nil {
                missing.append(mName)
                if let reason = mapping.markerConflictByModelIndex[mIdx], mismatchSet.insert(reason).inserted {
                    mismatchDetails.append(reason)
                }
            } else if let wf = mapping.wavelengthFallbackByModelIndex[mIdx] {
                let key = "\(wf.modelChannel)->\(wf.targetChannel)#\(wf.wavelengthNm)"
                if fallbackByPair.insert(key).inserted {
                    fallbackChannels.append(wf)
                }
            }
        }

        return ModelCompatibilityReport(
            requiredFeatures: requiredFeatures,
            missingRequiredFeatures: missing,
            wavelengthFallbackChannels: fallbackChannels,
            markerMismatchDetails: mismatchDetails
        )
    }

    /// Applies a trained portable `TrainedCellPhenotypeModel` to `summary`, strictly requiring every feature
    /// referenced by any decision-tree split node to resolve (zero silent substitution with zero) and blocking
    /// cross-matching of distinct biological markers at the same wavelength.
    public static func predict(
        using model: TrainedCellPhenotypeModel,
        summary: MaskStatsSummary,
        manualLabels: [UInt32: Int] = [:],
        allowWavelengthFallback: Bool = true
    ) throws -> CellPhenotypeClassificationResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard !model.trees.isEmpty, !model.trainedClasses.isEmpty, !model.featureNames.isEmpty else {
            throw CellPhenotypeClassifierError.incompatibleFeatures(missingFeatures: ["Model contains no trained trees"])
        }

        let (targetFeatureNames, targetVectors) = extractFeatureMatrix(from: summary)
        let isIdentityMapping = (targetFeatureNames == model.featureNames)

        var columnMap: [Int?] = []
        if !isIdentityMapping {
            let mapping = mapModelFeaturesDetailed(
                model.featureNames,
                toTargetFeatures: targetFeatureNames,
                allowWavelengthFallback: allowWavelengthFallback
            )
            columnMap = mapping.columnMap

            // Strictly require 100% of features referenced by any split node in any decision tree!
            let usedIndices = referencedSplitFeatureIndices(in: model)
            let importanceOrder = Dictionary(
                uniqueKeysWithValues: model.topFeatures.enumerated().map { ($0.element.name, $0.offset) }
            )
            let orderedRequiredIndices = usedIndices.sorted { lhs, rhs in
                let lRank = importanceOrder[model.featureNames[lhs]] ?? Int.max
                let rRank = importanceOrder[model.featureNames[rhs]] ?? Int.max
                if lRank != rRank { return lRank < rRank }
                return lhs < rhs
            }

            var missingRequired: [String] = []
            for mIdx in orderedRequiredIndices where columnMap[mIdx] == nil {
                if let conflict = mapping.markerConflictByModelIndex[mIdx] {
                    missingRequired.append("\(model.featureNames[mIdx]) (\(conflict))")
                } else {
                    missingRequired.append(model.featureNames[mIdx])
                }
            }
            if !missingRequired.isEmpty {
                throw CellPhenotypeClassifierError.incompatibleFeatures(missingFeatures: missingRequired)
            }
        }

        var unlabeledIndices: [Int] = []
        unlabeledIndices.reserveCapacity(summary.objects.count)
        for (idx, obj) in summary.objects.enumerated() {
            if let cls = manualLabels[obj.id], (1...8).contains(cls) {
                continue
            }
            unlabeledIndices.append(idx)
        }
        guard !unlabeledIndices.isEmpty else {
            throw CellPhenotypeClassifierError.noUnlabeledObjects
        }

        let numClasses = model.trainedClasses.count
        let modelFeatureCount = model.featureNames.count
        var predictions: [UInt32: CellPhenotypePrediction] = [:]
        predictions.reserveCapacity(unlabeledIndices.count)

        var uncertaintyList: [(cellID: UInt32, uncertainty: Double)] = []
        uncertaintyList.reserveCapacity(unlabeledIndices.count)

        var mappedFeat = isIdentityMapping ? [] : [Double](repeating: 0.0, count: modelFeatureCount)

        for objIdx in unlabeledIndices {
            let obj = summary.objects[objIdx]
            let rawFeat = targetVectors[objIdx]
            if !isIdentityMapping {
                for mIdx in 0..<modelFeatureCount {
                    if let tIdx = columnMap[mIdx], tIdx < rawFeat.count {
                        mappedFeat[mIdx] = rawFeat[tIdx]
                    } else {
                        mappedFeat[mIdx] = 0.0
                    }
                }
            }

            var avg = [Double](repeating: 0.0, count: numClasses)
            var validTrees = 0
            for tree in model.trees {
                let p = predictTree(tree, features: isIdentityMapping ? rawFeat : mappedFeat)
                if p.count == numClasses {
                    for c in 0..<numClasses { avg[c] += p[c] }
                    validTrees += 1
                }
            }
            let invTrees = validTrees > 0 ? (1.0 / Double(validTrees)) : 0.0

            var bestSlot = 0
            var bestProb = -1.0
            var probMap: [Int: Double] = [:]
            probMap.reserveCapacity(numClasses)
            for c in 0..<numClasses {
                let p = avg[c] * invTrees
                probMap[model.trainedClasses[c]] = p
                if p > bestProb {
                    bestProb = p
                    bestSlot = c
                }
            }
            let clampedConf = min(1.0, max(0.0, bestProb))
            let uncertainty = max(0.0, min(1.0, 1.0 - clampedConf))
            predictions[obj.id] = CellPhenotypePrediction(
                cellID: obj.id,
                predictedClass: model.trainedClasses[bestSlot],
                confidence: clampedConf,
                uncertainty: uncertainty,
                classProbabilities: probMap
            )
            uncertaintyList.append((obj.id, uncertainty))
        }

        uncertaintyList.sort { lhs, rhs in
            if abs(lhs.uncertainty - rhs.uncertainty) > 1e-9 {
                return lhs.uncertainty > rhs.uncertainty
            }
            return lhs.cellID < rhs.cellID
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return CellPhenotypeClassificationResult(
            predictionsByCellID: predictions,
            uncertainCellOrder: uncertaintyList.map(\.cellID),
            trainingCount: model.trainingCount,
            trainedClasses: model.trainedClasses,
            oobAccuracy: model.oobAccuracy,
            topFeatures: model.topFeatures,
            elapsedMs: elapsedMs,
            trainedModel: model
        )
    }

    /// Trains a deterministic Random Forest on `manualLabels` (`cellID -> class 1...8`) and predicts
    /// class labels + confidence + uncertainty for every remaining unlabeled cell in `summary`.
    public static func trainAndPredict(
        summary: MaskStatsSummary,
        manualLabels: [UInt32: Int],
        classNames: [Int: String] = [:],
        treeCount: Int = 64,
        maxDepth: Int = 8,
        minSamplesLeaf: Int = 1,
        seed: UInt64 = 0xF1E1D61A55000001
    ) throws -> CellPhenotypeClassificationResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let model = try train(
            summary: summary,
            manualLabels: manualLabels,
            classNames: classNames,
            treeCount: treeCount,
            maxDepth: maxDepth,
            minSamplesLeaf: minSamplesLeaf,
            seed: seed
        )
        let predicted = try predict(
            using: model,
            summary: summary,
            manualLabels: manualLabels
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return CellPhenotypeClassificationResult(
            predictionsByCellID: predicted.predictionsByCellID,
            uncertainCellOrder: predicted.uncertainCellOrder,
            trainingCount: predicted.trainingCount,
            trainedClasses: predicted.trainedClasses,
            oobAccuracy: predicted.oobAccuracy,
            topFeatures: predicted.topFeatures,
            elapsedMs: elapsedMs,
            trainedModel: model
        )
    }

    // MARK: - Feature Name Alignment Helpers

    private static func normalizedFeatureKey(_ name: String) -> String {
        var out = ""
        out.reserveCapacity(name.count)
        for ch in name.lowercased() {
            if ch.isWhitespace || ch == "_" || ch == "-" { continue }
            out.append(ch)
        }
        return out
    }

    private static func extractWavelengthNm(from channelLabel: String) -> Int? {
        let chars = Array(channelLabel.lowercased())
        var idx = 0
        var fallbackCandidate: Int? = nil
        while idx < chars.count {
            if chars[idx].isNumber {
                let start = idx
                while idx < chars.count && chars[idx].isNumber {
                    idx += 1
                }
                let digits = String(chars[start..<idx])
                if digits.count == 3, let val = Int(digits), (300...999).contains(val) {
                    // Check if immediately followed (after optional spaces) by "nm".
                    var probe = idx
                    while probe < chars.count && chars[probe].isWhitespace { probe += 1 }
                    if probe + 1 < chars.count && chars[probe] == "n" && chars[probe + 1] == "m" {
                        return val
                    }
                    if fallbackCandidate == nil {
                        fallbackCandidate = val
                    }
                }
            } else {
                idx += 1
            }
        }
        return fallbackCandidate
    }

    private static func referencedSplitFeatureIndices(in model: TrainedCellPhenotypeModel) -> Set<Int> {
        var usedIndices = Set<Int>()
        for tree in model.trees {
            for node in tree where node.leafProbs == nil && node.featureIndex >= 0 && node.featureIndex < model.featureNames.count {
                usedIndices.insert(node.featureIndex)
            }
        }
        if usedIndices.isEmpty {
            return Set(model.featureNames.indices)
        }
        return usedIndices
    }

    private struct FeatureMappingDetails {
        let columnMap: [Int?]
        let wavelengthFallbackByModelIndex: [Int: WavelengthChannelMatch]
        let markerConflictByModelIndex: [Int: String]
    }

    private static let genericChannelDescriptorTokens: Set<String> = [
        "ch", "channel", "chan", "wl", "wavelength", "nm", "laser", "ex", "em",
        "fluo", "fluorescence", "raw", "corr", "corrected", "dips", "denoised",
        "cam", "camera", "img", "image", "primary", "partner", "band", "filter",
    ]

    /// Splits a channel-metric feature name (`"CD38 (488 nm) Mean"`) into its channel prefix and metric suffix.
    private static func splitChannelMetric(_ featureName: String) -> (channelPrefix: String, metricSuffix: String)? {
        for suffix in channelMetricSuffixes where featureName.hasSuffix(suffix) {
            let prefix = String(featureName.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (prefix, suffix.trimmingCharacters(in: .whitespaces).lowercased())
        }
        return nil
    }

    /// Extracts specific biological marker/fluorophore tokens from a channel label, ignoring wavelength numbers
    /// (`405`, `488nm`, `637 nm`) and generic channel index descriptors (`Ch 1`, `C2`, `Channel`, `Raw`, `DIPS`).
    private static func biologicalMarkerTokens(from channelLabel: String) -> Set<String> {
        var rawTokens: [String] = []
        var current = ""
        for ch in channelLabel.lowercased() {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                rawTokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { rawTokens.append(current) }

        var markers = Set<String>()
        for tok in rawTokens {
            if genericChannelDescriptorTokens.contains(tok) { continue }
            // Strip pure digits (channel numbers or wavelengths like "488")
            if tok.allSatisfy(\.isNumber) { continue }
            // Strip wavelength+nm tokens like "405nm", "637nm"
            if tok.hasSuffix("nm") {
                let head = tok.dropLast(2)
                if !head.isEmpty && head.allSatisfy(\.isNumber) { continue }
            }
            // Strip generic channel index shorthands like "c1", "ch2", "ch03"
            if tok.hasPrefix("ch") {
                let tail = tok.dropFirst(2)
                if !tail.isEmpty && tail.allSatisfy(\.isNumber) { continue }
            }
            if tok.hasPrefix("c") && tok.count <= 3 {
                let tail = tok.dropFirst(1)
                if !tail.isEmpty && tail.allSatisfy(\.isNumber) { continue }
            }
            markers.insert(tok)
        }
        return markers
    }

    private static func mapModelFeaturesDetailed(
        _ modelFeatures: [String],
        toTargetFeatures targetFeatures: [String],
        allowWavelengthFallback: Bool
    ) -> FeatureMappingDetails {
        var exactMap: [String: Int] = [:]
        exactMap.reserveCapacity(targetFeatures.count)
        var normMap: [String: Int] = [:]
        normMap.reserveCapacity(targetFeatures.count)
        var normCounts: [String: Int] = [:]
        var waveCandidates: [String: [(index: Int, channelPrefix: String, wavelengthNm: Int, markers: Set<String>)]] = [:]

        for (idx, name) in targetFeatures.enumerated() {
            if exactMap[name] == nil {
                exactMap[name] = idx
            }
            let norm = normalizedFeatureKey(name)
            normCounts[norm, default: 0] += 1
            if normMap[norm] == nil {
                normMap[norm] = idx
            }
            if let split = splitChannelMetric(name),
               let nm = extractWavelengthNm(from: split.channelPrefix) {
                let wk = "\(nm)|\(split.metricSuffix)"
                let markers = biologicalMarkerTokens(from: split.channelPrefix)
                waveCandidates[wk, default: []].append((idx, split.channelPrefix, nm, markers))
            }
        }

        var columnMap: [Int?] = []
        columnMap.reserveCapacity(modelFeatures.count)
        var wavelengthFallbacks: [Int: WavelengthChannelMatch] = [:]
        var markerConflicts: [Int: String] = [:]

        for (mIdx, mName) in modelFeatures.enumerated() {
            if let exact = exactMap[mName] {
                columnMap.append(exact)
                continue
            }
            let norm = normalizedFeatureKey(mName)
            if normCounts[norm] == 1, let mapped = normMap[norm] {
                columnMap.append(mapped)
                continue
            }
            if let mSplit = splitChannelMetric(mName),
               let mNm = extractWavelengthNm(from: mSplit.channelPrefix) {
                let wk = "\(mNm)|\(mSplit.metricSuffix)"
                let candidates = waveCandidates[wk] ?? []
                if candidates.count == 1, let cand = candidates.first {
                    let modelMarkers = biologicalMarkerTokens(from: mSplit.channelPrefix)
                    let targetMarkers = cand.markers
                    // If both sides name specific biological markers and they do not match,
                    // NEVER cross-match unrelated markers acquired at the same wavelength!
                    if !modelMarkers.isEmpty && !targetMarkers.isEmpty && modelMarkers != targetMarkers {
                        markerConflicts[mIdx] = "marker conflict: \(mSplit.channelPrefix) ≠ \(cand.channelPrefix)"
                        columnMap.append(nil)
                        continue
                    }
                    // Identical biological markers at the same wavelength (e.g. "CD38 488nm" vs "Ch1 CD38 (488 nm)")
                    if !modelMarkers.isEmpty && modelMarkers == targetMarkers {
                        columnMap.append(cand.index)
                        continue
                    }
                    // Otherwise at least one side is a generic wavelength label (e.g. "405 nm" -> "DAPI 405nm"):
                    // only allow when caller explicitly allows wavelength fallback, and always record it for UI confirmation!
                    if allowWavelengthFallback {
                        columnMap.append(cand.index)
                        if modelMarkers != targetMarkers {
                            wavelengthFallbacks[mIdx] = WavelengthChannelMatch(
                                modelChannel: mSplit.channelPrefix,
                                targetChannel: cand.channelPrefix,
                                wavelengthNm: mNm
                            )
                        }
                        continue
                    } else {
                        markerConflicts[mIdx] = "unconfirmed channel mapping: \(mSplit.channelPrefix) → \(cand.channelPrefix)"
                        columnMap.append(nil)
                        continue
                    }
                }
            }
            columnMap.append(nil)
        }

        return FeatureMappingDetails(
            columnMap: columnMap,
            wavelengthFallbackByModelIndex: wavelengthFallbacks,
            markerConflictByModelIndex: markerConflicts
        )
    }

    // MARK: - Flat CART Inference & Recursive Gini Builder

    private static func predictTree(_ nodes: [PhenotypeTreeNode], features: [Double]) -> [Double] {
        guard !nodes.isEmpty else { return [] }
        var idx = 0
        var steps = 0
        let maxSteps = nodes.count
        while idx >= 0 && idx < nodes.count && steps < maxSteps {
            let node = nodes[idx]
            if let probs = node.leafProbs {
                return probs
            }
            guard node.featureIndex >= 0 && node.featureIndex < features.count else {
                break
            }
            let nextIdx = features[node.featureIndex] <= node.threshold ? node.leftIndex : node.rightIndex
            guard nextIdx >= 0 && nextIdx < nodes.count && nextIdx != idx else {
                break
            }
            idx = nextIdx
            steps += 1
        }
        return nodes[idx].leafProbs ?? []
    }

    private static func weightedLeafProbs(
        sampleIndices: [Int],
        trainY: [Int],
        classWeights: [Double],
        numClasses: Int
    ) -> (probs: [Double], totalWeight: Double, gini: Double) {
        var wCounts = [Double](repeating: 0.0, count: numClasses)
        var total = 0.0
        for idx in sampleIndices {
            let c = trainY[idx]
            let w = classWeights[c]
            wCounts[c] += w
            total += w
        }
        guard total > 0 else {
            return ([Double](repeating: 1.0 / Double(max(1, numClasses)), count: numClasses), 0, 0)
        }
        var probs = [Double](repeating: 0.0, count: numClasses)
        var sumSq = 0.0
        for c in 0..<numClasses {
            let p = wCounts[c] / total
            probs[c] = p
            sumSq += p * p
        }
        return (probs, total, max(0.0, 1.0 - sumSq))
    }

    @discardableResult
    private static func buildTree(
        sampleIndices: [Int],
        trainX: [[Double]],
        trainY: [Int],
        classWeights: [Double],
        numClasses: Int,
        numFeatures: Int,
        mTry: Int,
        depth: Int,
        maxDepth: Int,
        minSamplesLeaf: Int,
        rng: inout SplitMix64,
        importances: inout [Double],
        nodes: inout [PhenotypeTreeNode]
    ) -> Int {
        let leaf = weightedLeafProbs(
            sampleIndices: sampleIndices,
            trainY: trainY,
            classWeights: classWeights,
            numClasses: numClasses
        )
        if depth >= maxDepth || sampleIndices.count < minSamplesLeaf * 2 || leaf.gini <= 1e-9 || numFeatures == 0 {
            let idx = nodes.count
            nodes.append(.leaf(leaf.probs))
            return idx
        }

        // Partial Fisher-Yates feature subsample of size `mTry`.
        var featurePool = Array(0..<numFeatures)
        let k = min(mTry, numFeatures)
        for i in 0..<k {
            let j = i + rng.nextInt(upperBound: numFeatures - i)
            if i != j { featurePool.swapAt(i, j) }
        }

        var bestGain = 1e-9
        var bestFeature = -1
        var bestThreshold = 0.0

        var leftW = [Double](repeating: 0.0, count: numClasses)
        var rightW = [Double](repeating: 0.0, count: numClasses)
        var totalClassW = [Double](repeating: 0.0, count: numClasses)
        for idx in sampleIndices {
            let c = trainY[idx]
            totalClassW[c] += classWeights[c]
        }

        for fi in 0..<k {
            let f = featurePool[fi]
            var pairs: [(val: Double, idx: Int)] = sampleIndices.map { (trainX[$0][f], $0) }
            pairs.sort { $0.val < $1.val }

            for c in 0..<numClasses {
                leftW[c] = 0.0
                rightW[c] = totalClassW[c]
            }
            var wL = 0.0
            var wR = leaf.totalWeight

            for pos in 0..<(pairs.count - 1) {
                let sampleIdx = pairs[pos].idx
                let c = trainY[sampleIdx]
                let w = classWeights[c]
                leftW[c] += w
                rightW[c] -= w
                wL += w
                wR -= w

                let vCur = pairs[pos].val
                let vNext = pairs[pos + 1].val
                if vNext - vCur <= 1e-12 { continue }
                if (pos + 1) < minSamplesLeaf || (pairs.count - 1 - pos) < minSamplesLeaf { continue }
                guard wL > 1e-12, wR > 1e-12 else { continue }

                var sumSqL = 0.0
                var sumSqR = 0.0
                for cls in 0..<numClasses {
                    let pL = leftW[cls] / wL
                    let pR = rightW[cls] / wR
                    sumSqL += pL * pL
                    sumSqR += pR * pR
                }
                let giniL = max(0.0, 1.0 - sumSqL)
                let giniR = max(0.0, 1.0 - sumSqR)
                let weightedChildGini = (wL * giniL + wR * giniR) / leaf.totalWeight
                let gain = leaf.gini - weightedChildGini
                if gain > bestGain {
                    bestGain = gain
                    bestFeature = f
                    bestThreshold = 0.5 * (vCur + vNext)
                }
            }
        }

        guard bestFeature >= 0 else {
            let idx = nodes.count
            nodes.append(.leaf(leaf.probs))
            return idx
        }

        var leftIndices: [Int] = []
        var rightIndices: [Int] = []
        leftIndices.reserveCapacity(sampleIndices.count)
        rightIndices.reserveCapacity(sampleIndices.count)
        for idx in sampleIndices {
            if trainX[idx][bestFeature] <= bestThreshold {
                leftIndices.append(idx)
            } else {
                rightIndices.append(idx)
            }
        }
        guard !leftIndices.isEmpty, !rightIndices.isEmpty else {
            let idx = nodes.count
            nodes.append(.leaf(leaf.probs))
            return idx
        }

        importances[bestFeature] += bestGain * leaf.totalWeight

        let nodeIndex = nodes.count
        nodes.append(PhenotypeTreeNode(
            featureIndex: bestFeature,
            threshold: bestThreshold,
            leftIndex: -1,
            rightIndex: -1,
            leafProbs: nil
        ))
        let leftIndex = buildTree(
            sampleIndices: leftIndices,
            trainX: trainX,
            trainY: trainY,
            classWeights: classWeights,
            numClasses: numClasses,
            numFeatures: numFeatures,
            mTry: mTry,
            depth: depth + 1,
            maxDepth: maxDepth,
            minSamplesLeaf: minSamplesLeaf,
            rng: &rng,
            importances: &importances,
            nodes: &nodes
        )
        let rightIndex = buildTree(
            sampleIndices: rightIndices,
            trainX: trainX,
            trainY: trainY,
            classWeights: classWeights,
            numClasses: numClasses,
            numFeatures: numFeatures,
            mTry: mTry,
            depth: depth + 1,
            maxDepth: maxDepth,
            minSamplesLeaf: minSamplesLeaf,
            rng: &rng,
            importances: &importances,
            nodes: &nodes
        )
        nodes[nodeIndex] = PhenotypeTreeNode(
            featureIndex: bestFeature,
            threshold: bestThreshold,
            leftIndex: leftIndex,
            rightIndex: rightIndex,
            leafProbs: nil
        )
        return nodeIndex
    }
}
