import Foundation
import Metal
import MetalPerformanceShadersGraph

/// One graph per training or inference session. Data stays on the selected Metal device
/// between optimiser steps. Model files contain only the learned convolution kernels.
final class UNetGraph {
    let graph = MPSGraph()
    let queue: MTLCommandQueue
    let side: Int
    let input: MPSGraphTensor
    private var kernelTensors = [MPSGraphTensor]()
    private var layers = [MPSGraphTensor]()
    private var shapes = [[NSNumber]]()
    private var output: MPSGraphTensor { layers[layers.count - 1] }

    init(side: Int, weights: [Data]? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw StudioError("U-Net training and inference require a Metal device.")
        }
        self.queue = queue
        self.side = side
        let dimension = NSNumber(value:side)
        input = graph.placeholder(shape:[1,dimension,dimension,12],dataType:.float32,name:"terrain")
        var state: UInt64 = 0x6297_4256_9ea7_0f13
        var current = input
        var channels = 12
        func conv(_ count: Int, downsample: Bool = false, final: Bool = false) throws {
            let width = final ? 1 : 3
            let shape = [width,width,channels,count].map { NSNumber(value:$0) }
            let elements = width * width * channels * count
            let raw: Data
            if let weights {
                guard weights.indices.contains(shapes.count), weights[shapes.count].count == elements * 4 else {
                    throw StudioError("The U-Net model has an invalid kernel size.")
                }
                raw = weights[shapes.count]
            } else {
                let span = sqrt(Float(6) / Float(width * width * channels)) * (final ? 0.15 : 0.85)
                var random = [Float](repeating:0,count:elements)
                for i in random.indices {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    random[i] = (Float(state >> 40) / 8_388_608 - 1) * span
                }
                raw = random.withUnsafeBytes { Data($0) }
            }
            let tensor = graph.variable(with:raw,shape:shape,dataType:.float32,name:"kernel_\(shapes.count)")
            let step = downsample ? 2 : 1
            guard let descriptor = MPSGraphConvolution2DOpDescriptor(strideInX:step,strideInY:step,
                dilationRateInX:1,dilationRateInY:1,groups:1,paddingStyle:.TF_SAME,dataLayout:.NHWC,weightsLayout:.HWIO) else {
                throw StudioError("MPSGraph could not construct the U-Net kernel.")
            }
            let rawOutput = graph.convolution2D(current,weights:tensor,descriptor:descriptor,name:nil)
            current = final ? rawOutput : graph.leakyReLU(with:rawOutput,alpha:0.1,name:nil)
            channels = count
            shapes.append(shape)
            kernelTensors.append(tensor)
            layers.append(current)
        }
        var skips = [(MPSGraphTensor,Int,Int)]()
        var resolution = side
        for width in [24,48,96,192] {
            let reduce = width != 24
            try conv(width, downsample:reduce)
            try conv(width)
            if reduce { resolution /= 2 }
            if width != 192 { skips.append((current,channels,resolution)) }
        }
        for (skip,width,size) in skips.reversed() {
            // Duplicate each column and row separately. This keeps the gradient
            // in ordinary reshape/concatenation operations on all supported GPUs.
            let n = NSNumber(value:size), half = NSNumber(value:size / 2)
            let count = NSNumber(value:size * size / 4), c = NSNumber(value:channels)
            let src = graph.reshape(current,shape:[count,1,c],name:nil)
            let columns = graph.concatTensors([src,src],dimension:1,name:nil)
            let wide = graph.reshape(columns,shape:[half,1,n,c],name:nil)
            let rows = graph.concatTensors([wide,wide],dimension:1,name:nil)
            let up = graph.reshape(rows,shape:[1,n,n,c],name:nil)
            current = graph.concatTensors([up,skip],dimension:3,name:nil)
            channels += width
            try conv(width)
            try conv(width)
        }
        try conv(1,final:true)
        if let weights, weights.count != shapes.count { throw StudioError("Unsupported U-Net architecture.") }
    }

    private func data(_ array: [Float], channels: Int) throws -> MPSGraphTensorData {
        let buffer = array.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress else { return nil }
            return queue.device.makeBuffer(bytes:base,length:raw.count,options:.storageModeShared)
        }
        guard let buffer, array.count == side * side * channels else { throw StudioError("Invalid U-Net tile dimensions.") }
        let shape = [1,side,side,channels].map { NSNumber(value:$0) }
        return MPSGraphTensorData(buffer,shape:shape,dataType:.float32)
    }

    private func floats(_ result: MPSGraphTensorData?, count: Int) throws -> [Float] {
        guard let result else { throw StudioError("The U-Net did not produce a result.") }
        var values = [Float](repeating:0,count:count)
        values.withUnsafeMutableBytes { result.mpsndarray().readBytes($0.baseAddress!,strideBytes:nil) }
        guard values.allSatisfy(\.isFinite) else { throw StudioError("U-Net computation produced non-finite values.") }
        return values
    }

    func predict(_ features: [Float]) throws -> [Float] {
        let prediction = graph.run(with:queue,feeds:[input:try data(features,channels:12)],targetTensors:[output],targetOperations:nil)
        return try floats(prediction[output], count:side * side)
    }

    func train(_ samples: [([Float],[Float])], steps: Int) throws -> ([Data],[Float]) {
        let dimension = NSNumber(value:side)
        let expected = graph.placeholder(shape:[1,dimension,dimension,1],dataType:.float32,name:"target")
        let error = graph.subtraction(output,expected,name:nil)
        let square = graph.multiplication(error,error,name:nil)
        let loss = graph.mean(of:square,axes:[0,1,2,3],name:"mse")
        let gradients = graph.gradients(of:loss,with:kernelTensors,name:nil)
        let rates = graph.placeholder(shape:[1],dataType:.float32,name:"learning_rate")
        let beta1 = graph.constant(0.9,dataType:.float32), beta2 = graph.constant(0.999,dataType:.float32)
        let epsilon = graph.constant(1e-8,dataType:.float32)
        var updates = [MPSGraphOperation]()
        for (index,w) in kernelTensors.enumerated() {
            guard let grad = gradients[w] else { throw StudioError("Missing U-Net gradient at kernel \(index).") }
            let shape = shapes[index]
            let zeros = Data(count:4 * shape.reduce(1) { $0 * $1.intValue })
            let m = graph.variable(with:zeros,shape:shape,dataType:.float32,name:nil)
            let v = graph.variable(with:zeros,shape:shape,dataType:.float32,name:nil)
            let next = graph.adam(currentLearningRate:rates,beta1:beta1,beta2:beta2,epsilon:epsilon,values:w,
                                  momentum:m,velocity:v,maximumVelocity:nil,gradient:grad,name:nil)
            for (variable,value) in zip([w,m,v],next) { updates.append(graph.assign(variable,tensor:value,name:nil)) }
        }
        let tensors = try samples.map { (try data($0.0,channels:12),try data($0.1,channels:1)) }
        var history = [Float]()
        for step in 1...steps {
            try autoreleasepool {
                let sample = tensors[(step-1) % tensors.count]
                let rate = 0.0007 * sqrt(1 - pow(0.999,Double(step))) / (1 - pow(0.9,Double(step)))
                var scalar = Float(rate)
                guard let buffer = queue.device.makeBuffer(bytes:&scalar,length:4,options:.storageModeShared) else {
                    throw StudioError("Unable to allocate MPSGraph optimiser state.")
                }
                let lr = MPSGraphTensorData(buffer,shape:[1],dataType:.float32)
                let result = graph.run(with:queue,feeds:[input:sample.0,expected:sample.1,rates:lr],targetTensors:[loss],targetOperations:updates)
                history.append(try floats(result[loss],count:1)[0])
            }
        }
        let reads = kernelTensors.map { graph.read($0,name:nil) }
        let trained = graph.run(with:queue,feeds:[:],targetTensors:reads,targetOperations:nil)
        let values = try zip(reads,shapes).map { tensor,shape in
            let count = shape.reduce(1) { $0 * $1.intValue }
            return try floats(trained[tensor],count:count).withUnsafeBytes { Data($0) }
        }
        return (values,history)
    }
}
