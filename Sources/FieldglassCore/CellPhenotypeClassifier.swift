import Foundation

// MARK: - Interactive Cell Phenotype Classifier (Pure-Swift Random Forest)
//
// Lightweight, deterministic, zero-dependency Random Forest classifier over extracted
// `MaskObjectStat` features (morphology, per-channel fluorescence intensities, and spot counts).
// Designed for interactive active learning: label 10–20 example cells across 2+ classes in
// Cell Counter (Masks) mode, predict all remaining cells in < 30 ms, inspect out-of-bag accuracy
// and top driving features, and jump straight to the most uncertain cells to refine the boundary.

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

public struct CellPhenotypeFeatureImportance: Sendable, Equatable {
    public let name: String
    /// Normalized impurity-reduction importance summing to `1.0` across all features.
    public let importance: Double

    public init(name: String, importance: Double) {
        self.name = name
        self.importance = importance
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

    public init(
        predictionsByCellID: [UInt32: CellPhenotypePrediction],
        uncertainCellOrder: [UInt32],
        trainingCount: Int,
        trainedClasses: [Int],
        oobAccuracy: Double?,
        topFeatures: [CellPhenotypeFeatureImportance],
        elapsedMs: Double
    ) {
        self.predictionsByCellID = predictionsByCellID
        self.uncertainCellOrder = uncertainCellOrder
        self.trainingCount = trainingCount
        self.trainedClasses = trainedClasses
        self.oobAccuracy = oobAccuracy
        self.topFeatures = topFeatures
        self.elapsedMs = elapsedMs
    }
}

public enum CellPhenotypeClassifierError: LocalizedError, Equatable, Sendable {
    case insufficientClasses(found: Int)
    case insufficientExamplesPerClass(classID: Int, count: Int)
    case noUnlabeledObjects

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

    private final class TreeNode {
        let featureIndex: Int
        let threshold: Double
        let left: TreeNode?
        let right: TreeNode?
        let leafProbs: [Double]? // length == numClasses

        init(leafProbs: [Double]) {
            self.featureIndex = -1
            self.threshold = 0
            self.left = nil
            self.right = nil
            self.leafProbs = leafProbs
        }

        init(featureIndex: Int, threshold: Double, left: TreeNode, right: TreeNode) {
            self.featureIndex = featureIndex
            self.threshold = threshold
            self.left = left
            self.right = right
            self.leafProbs = nil
        }

        func predict(_ features: [Double]) -> [Double] {
            var node = self
            while let probs = node.leafProbs == nil ? Optional<Bool>.some(true) : nil {
                _ = probs
                let goLeft = features[node.featureIndex] <= node.threshold
                if let next = goLeft ? node.left : node.right {
                    node = next
                } else {
                    break
                }
            }
            return node.leafProbs ?? []
        }
    }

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

    /// Trains a deterministic Random Forest on `manualLabels` (`cellID -> class 1...8`) and predicts
    /// class labels + confidence + uncertainty for every remaining unlabeled cell in `summary`.
    public static func trainAndPredict(
        summary: MaskStatsSummary,
        manualLabels: [UInt32: Int],
        treeCount: Int = 64,
        maxDepth: Int = 8,
        minSamplesLeaf: Int = 1,
        seed: UInt64 = 0xF1E1D61A55000001
    ) throws -> CellPhenotypeClassificationResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let (featureNames, vectors) = extractFeatureMatrix(from: summary)
        let numFeatures = featureNames.count

        var trainIndices: [Int] = []
        var trainRawClasses: [Int] = []
        var unlabeledIndices: [Int] = []
        var countByClass: [Int: Int] = [:]

        for (idx, obj) in summary.objects.enumerated() {
            if let cls = manualLabels[obj.id], (1...8).contains(cls) {
                trainIndices.append(idx)
                trainRawClasses.append(cls)
                countByClass[cls, default: 0] += 1
            } else {
                unlabeledIndices.append(idx)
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
        guard !unlabeledIndices.isEmpty else {
            throw CellPhenotypeClassifierError.noUnlabeledObjects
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

        var trees: [TreeNode] = []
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

            let root = buildTree(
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
                importances: &featureImportances
            )
            trees.append(root)

            for i in 0..<nTrain where !inBag[i] {
                let probs = root.predict(trainX[i])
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

        // Predict every unlabeled object by averaging tree posterior distributions.
        let invTrees = 1.0 / Double(trees.count)
        var predictions: [UInt32: CellPhenotypePrediction] = [:]
        predictions.reserveCapacity(unlabeledIndices.count)

        var uncertaintyList: [(cellID: UInt32, uncertainty: Double)] = []
        uncertaintyList.reserveCapacity(unlabeledIndices.count)

        for objIdx in unlabeledIndices {
            let obj = summary.objects[objIdx]
            let feat = vectors[objIdx]
            var avg = [Double](repeating: 0.0, count: numClasses)
            for tree in trees {
                let p = tree.predict(feat)
                if p.count == numClasses {
                    for c in 0..<numClasses { avg[c] += p[c] }
                }
            }
            var bestSlot = 0
            var bestProb = -1.0
            var probMap: [Int: Double] = [:]
            probMap.reserveCapacity(numClasses)
            for c in 0..<numClasses {
                let p = avg[c] * invTrees
                probMap[trainedClasses[c]] = p
                if p > bestProb {
                    bestProb = p
                    bestSlot = c
                }
            }
            let clampedConf = min(1.0, max(0.0, bestProb))
            // Margin-aware uncertainty combining `1 - maxProb` so ties rank first for active learning.
            let uncertainty = max(0.0, min(1.0, 1.0 - clampedConf))
            predictions[obj.id] = CellPhenotypePrediction(
                cellID: obj.id,
                predictedClass: trainedClasses[bestSlot],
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

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return CellPhenotypeClassificationResult(
            predictionsByCellID: predictions,
            uncertainCellOrder: uncertaintyList.map(\.cellID),
            trainingCount: nTrain,
            trainedClasses: trainedClasses,
            oobAccuracy: oobAccuracy,
            topFeatures: Array(rankedFeatures.prefix(5)),
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Recursive Gini CART Builder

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
        importances: inout [Double]
    ) -> TreeNode {
        let leaf = weightedLeafProbs(
            sampleIndices: sampleIndices,
            trainY: trainY,
            classWeights: classWeights,
            numClasses: numClasses
        )
        if depth >= maxDepth || sampleIndices.count < minSamplesLeaf * 2 || leaf.gini <= 1e-9 || numFeatures == 0 {
            return TreeNode(leafProbs: leaf.probs)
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
            return TreeNode(leafProbs: leaf.probs)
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
            return TreeNode(leafProbs: leaf.probs)
        }

        importances[bestFeature] += bestGain * leaf.totalWeight

        let leftNode = buildTree(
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
            importances: &importances
        )
        let rightNode = buildTree(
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
            importances: &importances
        )
        return TreeNode(featureIndex: bestFeature, threshold: bestThreshold, left: leftNode, right: rightNode)
    }
}
