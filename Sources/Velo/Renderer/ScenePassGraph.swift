import Foundation
@preconcurrency import Metal

/// One offscreen stage of a scene that needs more than a single draw.
///
/// `fragment` names a function in the scene's own shader source. It is drawn
/// with the scene's `veloVertex` into a float texture `scale` times the size of
/// the canvas, and every later stage — including `veloFragment`, which always
/// runs last and always targets the canvas — can read it at the texture index
/// matching its position in the list.
struct ScenePass {
    let fragment: String
    var scale: Float = 1
    /// Most lines to draw, however tall the canvas. For a stage whose cost per
    /// pixel is high and whose picture is soft enough to enlarge: 4K is four
    /// times the work of 1080p and here would not show it.
    var tallest: Int?
    /// Redraw the left and right halves on alternate frames, keeping the other
    /// from last time. For a stage whose contents move slowly enough to be a
    /// frame old, at half the cost. The image must not depend on its neighbours
    /// across the middle.
    var alternates = false
}

/// The pipelines, textures and bindings behind a multi-pass scene.
///
/// Almost every visual is one fullscreen fragment and should stay that way: it
/// is the cheapest thing that works, and it is why most of them cost under a
/// millisecond. What a single pass cannot do is look at its own neighbourhood.
/// Real glow is light from *other* pixels spilling onto this one, and soft haze
/// is worth computing at half resolution only if something can upsample it
/// afterwards. Those need an image to read back, and this provides it.
///
/// A scene that declares no passes never touches this type.
final class ScenePassGraph {

    /// Most offscreen stages one scene may declare. Sizes the argument tables.
    static let maxPasses = 10

    let passes: [ScenePass]
    private let device: MTLDevice
    private let pipelines: [MTLRenderPipelineState]
    /// One table per stage per in-flight frame, plus one for the final draw.
    /// The GPU reads a table when the pass *executes*, so sharing one across
    /// stages would leave every stage seeing the last one's bindings.
    private let tables: [[MTL4ArgumentTable]]
    private(set) var textures: [MTLTexture] = []
    private var size = (width: 0, height: 0)
    /// Frames encoded into the current textures. Counted here and not by the
    /// scene, so two canvases sharing a scene cannot each get only one half.
    private var encoded = 0

    init?(
        device: MTLDevice, compiler: MTL4Compiler, library: MTLLibrary,
        passes: [ScenePass], framesInFlight: Int
    ) {
        precondition(passes.count <= Self.maxPasses)
        self.device = device
        self.passes = passes

        var built: [MTLRenderPipelineState] = []
        for pass in passes {
            let vertex = MTL4LibraryFunctionDescriptor()
            vertex.name = "veloVertex"
            vertex.library = library
            let fragment = MTL4LibraryFunctionDescriptor()
            fragment.name = pass.fragment
            fragment.library = library
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.vertexFunctionDescriptor = vertex
            descriptor.fragmentFunctionDescriptor = fragment
            descriptor.colorAttachments[0]?.pixelFormat = .rgba16Float
            do {
                built.append(try compiler.makeRenderPipelineState(descriptor: descriptor))
            } catch {
                print("[velo] PASS FAILED (\(pass.fragment)): \(error)")
                fflush(stdout)
                return nil
            }
        }
        pipelines = built

        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxBufferBindCount = 4
        tableDescriptor.maxTextureBindCount = Self.maxPasses
        var perFrame: [[MTL4ArgumentTable]] = []
        for _ in 0..<framesInFlight {
            var perPass: [MTL4ArgumentTable] = []
            for _ in 0...passes.count {
                guard let t = try? device.makeArgumentTable(descriptor: tableDescriptor)
                else { return nil }
                perPass.append(t)
            }
            perFrame.append(perPass)
        }
        tables = perFrame
    }

    /// Match the canvas. Returns the textures this replaced, which the caller
    /// must keep alive until no in-flight frame can still be reading them, or
    /// nil when nothing changed.
    func resize(width: Int, height: Int) -> [MTLTexture]? {
        if size == (width, height), textures.count == passes.count { return nil }
        var fresh: [MTLTexture] = []
        for pass in passes {
            var scale = pass.scale
            if let tallest = pass.tallest { scale = min(scale, Float(tallest) / Float(height)) }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: max(1, Int(Float(width) * scale)),
                height: max(1, Int(Float(height) * scale)),
                mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            guard let t = device.makeTexture(descriptor: descriptor) else { return nil }
            fresh.append(t)
        }
        let old = textures
        textures = fresh
        size = (width, height)
        encoded = 0
        return old
    }

    /// Record every offscreen stage, in order.
    func encode(
        on commandBuffer: MTL4CommandBuffer, slot: Int,
        uniforms: MTLBuffer, data: MTLBuffer, history: MTLBuffer?
    ) {
        guard textures.count == passes.count else { return }
        for i in passes.indices {
            let descriptor = MTL4RenderPassDescriptor()
            descriptor.colorAttachments[0].texture = textures[i]
            // New textures hold garbage, so the first frame is always whole.
            let half = passes[i].alternates && encoded > 0
            descriptor.colorAttachments[0].loadAction = half ? .load : .dontCare
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
            else { continue }
            Self.waitForEarlierPasses(encoder)
            encoder.setRenderPipelineState(pipelines[i])
            if half {
                let w = textures[i].width, middle = w / 2
                let left = encoded % 2 == 0
                encoder.setScissorRect(MTLScissorRect(
                    x: left ? 0 : middle, y: 0,
                    width: left ? middle : w - middle, height: textures[i].height))
            }
            let table = tables[slot][i]
            bind(table, reading: i, uniforms: uniforms, data: data, history: history)
            encoder.setArgumentTable(table, stages: .fragment)
            encoder.setArgumentTable(table, stages: .vertex)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        encoded += 1
    }

    /// The table for the final draw, with every stage's output bound.
    func finalTable(
        slot: Int, uniforms: MTLBuffer, data: MTLBuffer, history: MTLBuffer?
    ) -> MTL4ArgumentTable {
        let table = tables[slot][passes.count]
        bind(table, reading: textures.count, uniforms: uniforms, data: data, history: history)
        return table
    }

    private func bind(
        _ table: MTL4ArgumentTable, reading count: Int,
        uniforms: MTLBuffer, data: MTLBuffer, history: MTLBuffer?
    ) {
        table.setAddress(uniforms.gpuAddress, index: 0)
        table.setAddress(data.gpuAddress, index: 1)
        if let history { table.setAddress(history.gpuAddress, index: 2) }
        for i in 0..<count { table.setTexture(textures[i].gpuResourceID, index: i) }
    }

    /// Metal 4 tracks no hazards. This covers both directions at once: a stage
    /// reading what the previous one just wrote, and the first stage of a frame
    /// overwriting a texture the *previous frame* may still be sampling, since
    /// the textures are shared across in-flight frames.
    static func waitForEarlierPasses(_ encoder: MTL4RenderCommandEncoder) {
        encoder.barrier(afterQueueStages: .fragment,
                        beforeStages: .fragment,
                        visibilityOptions: .device)
    }
}
