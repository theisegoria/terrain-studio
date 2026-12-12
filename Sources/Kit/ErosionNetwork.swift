import Foundation

/// Small local residual regressor trained on the same conservative solver used for export.
/// It never participates in the authoritative terrain path.
struct ErosionNetwork: Codable, Sendable {
    static let features = 12
    static let hidden = 12
    let version: Int
    var projection: [Double]
    var output: [Double]
    var bias: Double

    private init() {
        version = 1
        projection = (0..<(Self.hidden * Self.features)).map { 0.22 * sin(Double($0 + 1) * 1.174) }
        output = (0..<Self.hidden).map { 0.035 * cos(Double($0 + 1) * 2.432) }
        bias = 0
    }

    static func features(_ h: [UInt16], _ n: Int, _ i: Int, _ project: Project) -> [Double] {
        var input = [Double]()
        input.reserveCapacity(Self.features)
        for delta in [-n-1,-n,-n+1,-1,1,n-1,n,n+1] {
            input.append(max(-3, min(3, (Double(h[i + delta]) - Double(h[i])) / 300)))
        }
        input.append(project["rain"] / 2)
        input.append(project["talus"])
        input.append(project["iterations"] / 10)
        input.append(1)
        return input
    }

    private func evaluate(_ x: [Double], _ activation: inout [Double]) -> Double {
        var result = bias
        for j in 0..<Self.hidden {
            var value = 0.0
            for k in 0..<Self.features { value += x[k] * projection[j * Self.features + k] }
            activation[j] = tanh(value)
            result += output[j] * activation[j]
        }
        return result
    }

    private mutating func update(_ x: [Double], target: Double, rate: Double) {
        var activation = [Double](repeating: 0, count: Self.hidden)
        let error = max(-2, min(2, evaluate(x, &activation) - target))
        for j in 0..<Self.hidden {
            let gradient = error * output[j] * (1 - activation[j] * activation[j])
            for k in 0..<Self.features {
                projection[j * Self.features + k] -= rate * gradient * x[k]
            }
            output[j] -= rate * error * activation[j]
        }
        bias -= rate * error
    }

    static func train() throws -> Self {
        var examples = [([Double],Double)]()
        for index in 0..<6 {
            var p = Project()
            p["seed"] = Double(37 + index * 41)
            p["iterations"] = Double([4,8,12,6,8,10][index])
            p["rain"] = [0.6,1.2,1.8,1.8,1.2,0.6][index]
            p["talus"] = [0.3,0.56,0.8,0.56,0.8,0.3][index]
            let terrain = try Landscape(p, size: 65, cancellable: false)
            for z in stride(from: 1, to: 64, by: 3) {
                for x in stride(from: 1 + index % 3, to: 64, by: 3) {
                    let i = z * 65 + x
                    let target = (Double(terrain.height[i]) - Double(terrain.original[i])) / 200
                    examples.append((features(terrain.original,65,i,p),target))
                }
            }
        }
        var network = Self()
        for epoch in 0..<12 {
            for k in examples.indices {
                let (x,y) = examples[(k * 997 + epoch * 137) % examples.count]
                network.update(x,target:y,rate:0.009 / (1 + Double(epoch) * 0.2))
            }
        }
        return network
    }

    static let trained: Result<Self, Error> = Result { try train() }

    func predict(_ h: [UInt16], n: Int, project: Project, mask: [Bool]) -> [UInt16] {
        guard project["iterations"] >= 1 else { return h }
        var result = h, activation = [Double](repeating: 0, count: Self.hidden)
        for z in 1..<(n - 1) {
            for x in 1..<(n - 1) {
                let i = z * n + x
                if mask[i] { continue }
                let features = Self.features(h,n,i,project)
                let delta = evaluate(features, &activation) * 200
                result[i] = UInt16(min(65535,max(0,(Double(h[i]) + delta).rounded())))
            }
        }
        return result
    }

    static func load(_ path: String) throws -> Self {
        let model = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath:path)))
        guard model.version == 1, model.projection.count == Self.hidden * Self.features,
              model.output.count == Self.hidden,
              (model.projection + model.output + [model.bias]).allSatisfy({ abs($0) <= 100 }) else {
            throw StudioError("Invalid erosion model version, dimensions or weights.")
        }
        return model
    }

    func report(project: Project) throws -> String {
        let reference = try Landscape(project, size: 65)
        let estimate = predict(reference.original,n:65,project:project,mask:reference.protected)
        func rms(_ sample: [UInt16]) -> Double {
            var squared = 0.0
            for i in sample.indices {
                let difference = Double(sample[i]) - Double(reference.height[i])
                squared += difference * difference
            }
            return sqrt(squared / Double(sample.count))
        }
        let result: [String:Any] = [
            "width":65, "seed":Int(project["seed"]), "parameters":projection.count + output.count + 1,
            "learnedRMSEcm":rms(estimate), "unmodifiedRMSEcm":rms(reference.original),
            "reference":"full erosion on the same 65 by 65 grid"
        ]
        return String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self)
    }
}
