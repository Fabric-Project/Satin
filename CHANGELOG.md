# Satin 2.0 Changelog

## Published attributes and points

- New `PublishedAttribute`: an attribute whose contents never change once published, so geometries, held values and recorded draws can share it while its producer publishes the next. It wraps a buffer as it is, such as a compute pass's output or a plugin's own, with an `AttributeLayout` (scalar type, component count, byte offset and stride) and a process-wide unique `version`. `PublishedAttribute.publishing(_:scalar:components:allocator:)` copies an array into a new buffer from a `GPUAllocator`. A layout a vertex descriptor can't describe (more than four components, or a stride not a multiple of four) is pulled: bound to its slot and read by its shader directly.
- New `Points`: published attributes by meaning (`PointAttribute`: position, normal, color, texcoord, size, or custom names), connectivity (`PointTopology`: every point, strips, or an index list) and bounds, known or unknown. Standard attributes take fixed slots and custom ones `Custom0`–`Custom8` in the order given, resolved once when the points are made; a missing position, a duplicate, a short attribute, too many custom attributes or an index past the last point throws `PointsError`. Strips become one index list with a restart between each, made once. `Geometry(context:points:primitiveType:)` and `Geometry.setPoints(_:)` bind every attribute without copying, unbind the slots the previous points had and these lack, and keep the vertex descriptor when the layout is unchanged.
- New `GPUStrokeTessellation`: strokes published points into ribbon triangles on the GPU with no readback, a best-effort match for `StrokeGeometry`: joins, caps, dots, trim by strip or in order, dashes (at most `dashesPerSegment` per segment), layer depth, texture Stretch or Reveal over each piece or the whole path, and bent normals. Ten passes, each one thread per point or one 256-point block except two single-thread carries: measure distances along each strip and each point's distinct neighbors with block scans, so repeated points join the line and long strips measure in parallel; offset the strips; count each point's triangles exactly; scan the counts in 256-point blocks, then across blocks, writing the draw's vertex count; emit each point's triangles at its offset. The result is Points whose count the GPU wrote (`drawArguments`), in buffers sized by `maximumTriangles`: a solid line pays for caps per strip, a dashed one per point. Inputs are sanitized, loops are bounded, and needing more than `maximumVertexCount(device:)` vertices (each buffer within the device's largest, all within a quarter of its recommended working set) throws `tooManyVertices`. `.size` multiplies the width and `.color` carries along. The caller compiles `source` (`functionNames`) and passes the pipelines to `encode`.
- `Points.drawArguments` (`PointsDrawArguments`): a count of points a GPU pass wrote, for implicit topology; `Geometry` draws it indirectly, `GPUStrokeTessellation` strokes only that many, and `GeometryDrawContext.drawPrimitives(type:indirectBuffer:indirectBufferOffset:)` records such draws. Its initializer throws `drawArgumentsOutOfRange` unless the whole record is 4-byte aligned inside its buffer. Strips must be in order and apart (`stripsOutOfOrder`), and an empty index list or strips draw nothing (`drawsNothing`).
- `StrokeGeometry.update(strokes:pieces:bend:)` bends normals as the GPU tessellator does. `Stroke.strokes(from:style:closesAll:)` makes strokes from points the CPU wrote, and `PublishedAttribute.isCPUWritten` and `cpuFloats(components:)` say whether, and read them, with no GPU wait.
- Materials that read normals (Standard, Physical, MatCap, Normal Color, Basic Diffuse) compile for geometry without them, such as points with only positions: `SATIN_SKIN_NORMAL` gives +z when there is no `HAS_NORMAL`.
- New `PointAttribute.previousPosition`: where each point was last frame, bound to `VertexAttributeIndex.PreviousPosition` (`Custom10`), so materials that output velocity measure each point's own motion rather than only its object's and the camera's.
- New `VertexAttributeIndex.PointSize` (`Custom9`). Basic Color, Basic Texture, Basic Diffuse, Standard, Physical, MatCap, Depth, Normal Color, UV Color and Basic Point materials multiply their point size by it when a geometry has it (`SATIN_POINT_SIZE`).
- `StandardMaterial`, and so `PhysicalMaterial`, sets Point Size to 1 when made, as the other materials do; it was unset until changed.
- New point sprites: `Material.pointSprite` (`PointSprite`: `.square`, `.disc`, `.texture`) shapes each point a material draws, with `pointSpriteSoftness` for a disc and `pointSpriteTexture` / `pointSpriteTextureTransform` for a texture. It applies only to draws of points: `DrawLayout.points` (a mesh whose geometry's primitive is `.point`) compiles a variant with `SATIN_POINT_PRIMITIVE`, so the same material draws triangles unchanged. Shaders opt in with `SATIN_POINT_SPRITE_FRAGMENT_DATA` and `SATIN_POINT_SPRITE(color)` from `PointSprite.metal`, which expand to nothing elsewhere; a sprite multiplies the color and discards what it leaves transparent. Uniforms bind per draw at `FragmentBufferIndex.PointSprite`, the texture at `FragmentTextureIndex.PointSprite`. Basic Color, Basic Texture, Basic Diffuse, Standard, Physical, Depth, Normal Color, UV Color and MatCap take it; MatCap gains a Point Size.
- Basic Texture and UV Color compile for geometry without texture coordinates, such as points, reading zero.
- `Geometry.suppliedBounds` gives bounds from outside, used instead of scanning positions. `Geometry.boundsAreKnown` is false for published positions without them, and a mesh drawing such a geometry is never frustum culled (`Renderable.cullingBoundsAreKnown`).
- `Geometry` announces an attribute change (`onUpdate`) only once `vertexDescriptor` reflects it. `addAttribute`, `removeAttribute` and `removeAttributes` announced before updating the tables the descriptor is built from, so a mesh reading the layout on the announcement cached the previous one. It then drew new buffers with old strides and slots: a stride change, or a removed attribute, kept its old layout. `setPoints` is one change: no announcement shows a mix of old and new slots. New `Geometry.changeAttributes(_:)` groups any series of attribute changes the same way.
- `Geometry.drawArguments` and `Geometry.drawsNothing` are readable, so code that reads a geometry's primitives itself, such as a compute pass, uses the live GPU-written count rather than `vertexCount`, which is then only the capacity.
- `Geometry.recordBindings(in:)` is public, for a geometry subclass that issues its own draw call, such as an instanced one.
- `VertexAttributeIndex.Custom11` and `VertexBufferIndex.Custom11` are removed: the buffer slot was 31, past Metal's last vertex buffer index, 30.

## Strokes

- New `StrokeGeometry`: ribbons through 3D points, tessellated in SatinCore (`appendStrokeGeometryData`) into storage the geometry keeps and reuses, so strokes rebuilt every frame allocate only when they grow. `update(points:)` draws one line with one color or per-point colors; `update(strokes:)` draws separate `Stroke`s in one geometry, with gaps between them. A stroke of one point with a round cap draws a dot. `Stroke.dashed(length:gap:offset:)` cuts a stroke into dashes along its length, each with real caps and joins. `Stroke.trimmed(start:end:)` keeps the part between two fractions of its length, for revealing a line, and `Stroke.totalLength` gives that length. Both cuts take `revealingTexture`, which keeps the texture where it was on the whole line instead of fitting it to the piece, through `Stroke.textureRange`. `update(strokes:pieces:)` can make one piece per stroke, or group strokes under parent pieces, for animating with a joint palette. `Stroke.Style` sets each stroke's width, `Stroke.Join` (miter, bevel, round), `Stroke.Cap` (butt, square, round), miter limit, up vector and round resolution; per-point width scales and colors are optional. Texture u runs along a stroke from tip to tip, caps included, and v across its width, 1 on the left and 0 on the right, and a dot's texture lies flat across it. Turns under 15° share one rib along their bisector, so a sampled curve is one continuous strip, and its inner side twists over where the curve is tighter than the half width. Sharper turns pivot on the line: each segment keeps its own rails, joins fill the outer side, and the inner side overlaps. Triangles run in the order the line is drawn, so the later part covers the earlier. Each vertex carries its side, width scale, corner type, core point and neighbor point (`.Custom0`–`.Custom2`) so a shader can rebuild a camera-facing offset.
- New `BezierPath`: lines, quadratics and cubics in 3D, open or closed, sampled adaptively by turn angle with `sampledPoints(angleLimit:)`. `Stroke(path:color:style:angleLimit:simplifyTolerance:)` draws one, closed when the path is.
- New `simplifyPolyline(_:tolerance:closed:)`: Ramer-Douglas-Peucker thinning that keeps a closed loop's shape.
- `InterleavedBuffer.updateData(data:stride:count:source:)` accepts a nil pointer, as `ElementBuffer.updateData` does.
- `BasicColorMaterial`, `BasicTextureMaterial`, `BasicDiffuseMaterial` and `MatCapMaterial` multiply by a geometry's vertex colors, alpha included, when it has them.
- Example: Strokes, with every join and cap, separate strokes in one geometry, an editable bezier path and a moving trail.

## Fewer copies per draw

- `Context` is a final class instead of a struct. All its properties were already `let`; equality and hashing still compare the configuration. A draw now retains one object where it copied a device, a command queue, an allocator and the formats three times.
- A shader's layout-variant lookup reads only the variant's pipeline, usage and failure flag, instead of copying its whole configuration on every draw.

## GPU allocator

- New `GPUAllocator`: heap-backed textures and buffers in three memory classes (`gpuOnly`, `cpuWrites`, `cpuReads`). Each call returns a new object; its memory returns to the heap when its last owner releases it, so allocations may escape safely. Includes a budget with device fallback, `trim()` and per-class statistics.
- Heaps are sized from the requests that create them: each new heap holds `requestsPerHeap` (8) of its first request and at least doubles the class's previous heap, within per-class `HeapSizing` bounds (`gpuOnly` 16 MiB – 1 GiB, `cpuWrites` and `cpuReads` 4 – 64 MiB). A 4K bgra8 image gets a heap of about 260 MiB on first use; a small renderer's first heap is 16 MiB. `HeapSizing.initialSize` sets a class's first heap when the workload is known. The dedicated-allocation threshold is off by default, so full-resolution images come from heaps.
- `Context` carries a `gpuAllocator`. Contexts share heaps only when handed the same allocator; every context Satin derives internally (render contexts, post-processing, view renderer defaults) passes its parent's. The allocator is not part of a context's equality, hash or interned index.
- Recorded shadow-map versions and frame-arena chunks come from the context's allocator. Recording shadowed lights in an Iterator no longer makes new device allocations every frame; steady frames reuse heap memory.

## Frame contract: target-wide scene occurrences

- Recorded scenes contribute lights and shadow casters alongside colour draws. All occurrences in
  one target share lighting and shadows, while each keeps its transforms, material inputs and pose.
- Shadow passes replay captured commands with each light's views instead of revisiting live objects.
  Custom shadow pipelines and bindings remain intact. Colour pipelines resolve complete lighting
  counts after collection; renderOrder sorting includes both root and recorded draws.
- Captured shadow maps are versioned. Pending unencoded maps cannot become another submission's
  cache dependency, and abandoning a recording invalidates its own pending versions. Static maps
  remain reusable after encoding. Failure to create a render encoder now throws a SubmissionError.

## Tessellation example

- The example uses dynamic per-mesh tessellation preparation, rather than freezing the first factors. Animated factors stay above zero so starting at time zero does not discard every patch.

## Dynamic geometry bounds

- Culling no longer builds a triangle BVH just to compute bounds. Bounds reuse an already-current hierarchy or scan positions, so morphing and regenerated meshes avoid a hierarchy build per frame. Spatial queries still build the hierarchy lazily. Bounds scans respect interleaved position offsets.

## Stage 4: one drawing thread, plain command buffers

- Queued encoding is gone: `RenderEncoder.renderQueue`, `PostProcessEncoder.renderQueue`, submission
  admission, `GPUCommandRecording` / `RecordedGPUCommands`, `RecordedGPUWork`, `RecordedComputeWork`,
  `ComputeCommandEncoder`, `ComputeEncodingContext` and `holdUntilCompleted(_:)`.
  Satin encodes into the caller's command buffer on whichever thread draws. A host that wants rendering
  off the main thread moves the whole frame there; raw Metal and MPS work in the same command buffer
  then keeps call order with Satin's passes.
- Removed the unused render-queue experiment: `Renderer(context:renderQueue:)`, parameter UI
  channels and mirrors, the private display-link thread and queued camera input. View lifecycle,
  display ticks and input run directly on main. Threading is deferred; direct Satin callers keep
  one execution owner for their scene and renderer. Examples use ordinary parameter values again.
- Scenes owned by different threads no longer race: the process-wide transform epoch and structure
  token counters are atomic. A change in one scene only costs another scene's objects one extra
  ancestor walk.
- Read-only compute inputs Satin owns (automatic uniforms, registered `UniformBuffer` / `StructBuffer`
  inputs) are copied as they're bound: up to 4 KB with `setBytes`, larger into storage held until the
  command buffer completes. A processor updated more often than its ring has slots, inside an
  Iterator for instance, no longer rewrites what earlier dispatches read. Raw `MTLBuffer` and
  texture bindings are unchanged. Writable or unknown-access compute buffers bind their original
  storage. Large encoder-only read-only inputs use dedicated copies retained by Metal.
- `Satin.xcodeproj` and the Example now target macOS 15, iOS 18 and visionOS 2, as `Package.swift` does.
- Compute is plain Metal again: `update(_ commandBuffer:)`, `update(_ computeEncoder:)`, `bind`,
  `bindUniforms`, `dispatchThreads` / `dispatchThreadgroups` and the `pre…` hooks take an
  `MTLComputeCommandEncoder`.
- Post-processing draws throw, as scene draws do, and stay `open`; overrides call `super` with `try`.
- Per-view vertex uniforms are reserved while recording and written when the submission encodes.
  Hooks bind `vertexUniforms` as before; reading or copying its bytes while recording isn't supported.
- `PointShadow.recordsCastersOnceForAllFaces` and `PacketRecorder.alignsViewSlots` are gone. Casters
  are recorded once for every point-light face, and separately encoded views use 256-byte-aligned slots.


## Deferred shadow variants

- Deferred lighting keeps shadow support when a renderer first draws an unshadowed target and later records a shadowed one. Target-wide counts still control whether shadow resources and sampling are included.

## Material texture ownership

- Named texture properties on post-processing, motion-blur and AR post materials now share their retained binding slot. Generic slot replacement or removal updates the property too, preventing stale `unowned` texture access without adding duplicate ownership.

## Context Init

In Satin 1.0, an object’s `Context` could change out from under it (was a var) causing some subtle issues, and `Context` was assigned lazily. In Satin 2.0, all objects have a let `Context`, thus requiring new initializers. This change fixes a class of bugs, and for most use cases, a Satin `Context` does not change, so we decided this would be an acceptable change. 

## Renderer Clarification

In Satin 1.0, there were a few classes with the name ‘Renderer’ which served different roles. In Satin 2.0, we wanted to simplify and clarify class names by their responsibilities. We now have a suite of `RenderEncoder` objects, and a suite of `Renderer` objects.

***Render Encoder Class Responsibilities***
* Handling Satin specific scene graph traversal
* Ordering passes based on material, lighting and shadow needs
* Encoding commands to a command buffer

***Renderer Responsibilities***
* Handling draw loops / display links and eventually threading
* Handling Metal Surfaces 
* Integrating with platform specific views

### RenderEncoders

Classes that encode work into a `MTLCommandBuffer`. They have no display link, no command queue, and no frame index.

| Old name | New name |
|---|---|
| `Renderer` | `RenderEncoder` |
| `PostProcessor` | `PostProcessEncoder` |
| `ARBackgroundRenderer` | `ARBackgroundEncoder` |
| `ARBackgroundDepthRenderer` | `ARBackgroundDepthEncoder` |
| `ARMatteRenderer` | `ARMatteEncoder` |
| `ARPostProcessor` | `ARPostProcessEncoder` |

New Render Post Process Encoders

| Class | Description |
|---|---|
| `SsaoPostProcessEncoder` | Applies Screen Space Ambient Occlusion |
| `MotionBlurPostProcessEncoder` | Applies velocity map motion blur |
| `BokehDepthOfFieldPostProcessEncoder` | Applies fast separable depth of field blur |
| `SsgiPostProcessEncoder` | Applies experimental Screen Space Global Illumination | 


### Renderers

Classes that own the render loop: display link, command queue, GPU sync semaphore, and frame index.

**New `Renderer` abstract base** (`Sources/Satin/Views/Renderer.swift`) consolidates the shared infrastructure that was previously duplicated between `MetalViewRenderer` and `MetalLayerRenderer`:

| Old name | New name | Notes |
|---|---|---|
| *(new)* | `Renderer` | Abstract base; owns render loop infrastructure |
| `MetalViewRenderer` | `ViewRenderer` | Subclasses `Renderer`; owns `MetalView` and input event stubs |
| `MetalLayerRenderer` | `SpatialRenderer` | Subclasses `Renderer`; owns `LayerRenderer` and visionOS AR session |

`MetalViewController` now accepts a `ViewRenderer` (previously `MetalViewRenderer`).

---

## Updated Lighting / Shadows

All three light types — `DirectionalLight`, `PointLight`, and `SpotLight` — now support shadow casting. Enable shadows on any light by setting `castShadow = true`. Each light type gets its own shadow class (`DirectionalShadow`, `PointShadow`, `SpotShadow`) with tunable parameters:

```swift
let spot = SpotLight(context: context, color: .one, intensity: 2.0, radius: 8.0, angleInner: 30.0, angleOuter: 45.0)
spot.castShadow = true
spot.shadow.resolution = (width: 2048, height: 2048)
spot.shadow.bias = 0.00005
spot.shadow.strength = 0.8
```

`SpotLight` additionally supports a `projectionTexture` for cookie and projector effects, controlled by `projectionMode`:

- `.mask` — the texture modulates the spot's intensity (cookie / gobo effect)
- `.color` — the texture's RGB is projected as colored light onto shadow-receiving geometry

```swift
spot.projectionTexture = myTexture
spot.projectionMode = .color   // or .mask
```

---

## Render Mode support

Satin now supports three rendering modes: `forward`, `forwardPlus`, and `deferredGeometry`.

**`forward`** is the simplest mode: one pass, one color output. Use it when you don't need any post-processing that requires surface data (normals, PBR properties, velocity).

**`forwardPlus`** renders geometry in a single pass but simultaneously writes auxiliary surface data — albedo, normals, PBR, velocity, emissive — to additional render targets alongside color. Use this when you want post-process effects (SSAO, SSGI, motion blur, depth of field) without the overhead of a separate geometry prepass.

**`deferredGeometry`** splits rendering into two passes: a geometry pass that writes surface properties to a G-buffer, followed by a fullscreen lighting resolve pass. Unlit materials always render in a subsequent forward pass on top. Use this for scenes with many dynamic lights where the deferred lighting model reduces per-fragment work.

Enabling `forwardPlus` or `deferredGeometry` unlocks auxiliary G-buffer outputs alongside the color attachment. Only enable outputs that are actually consumed by a post-processor — each active flag costs a texture allocation and a color attachment write per fragment.

```swift
let context = Context(
    device: device,
    sampleCount: 1,
    colorPixelFormat: .bgra8Unorm,
    depthPixelFormat: .depth32Float,
    renderingMode: .forwardPlus,
    activeOutputs: [.color, .normals, .velocity]
)
```

`activeOutputs` is an `OptionSet` (`RendererOutputs`). Available flags: `.color` (always present), `.albedo`, `.normals`, `.pbr`, `.velocity`, `.emissive`. The `RenderEncoder` inherits `activeOutputs` from the Context; you can reassign it after construction, but doing so triggers pipeline recompilation on the next frame. MRT output requires `sampleCount == 1`.

### Custom Material Shader API

All Satin surface materials have been updated to write to a `SurfaceOutput` struct. Custom surface materials implement `evaluateSurface()` and populate it — the framework handles lighting and routes the result to the correct G-buffer attachments via `buildFragmentOutput()`. Unlit materials skip `SurfaceOutput` entirely and return a `FragmentOutput` directly using `buildColorFragmentOutput()`. The active attachments in `FragmentOutput` are controlled at compile time by `OUTPUT_*` preprocessor defines injected from the Context, so custom shaders don't need to conditionally compile against each mode manually.

---

## Alpha Order-Independent Transparency

Satin now supports Apple image-block order-independent transparency (OIT), which solves the classic problem of alpha-blended objects rendering incorrectly without CPU depth sorting. Enable it by passing `alphaOitEnabled: true` to `Context`.

When enabled, `blending = .alpha` uses Apple’s tile-memory image-block API on `MTLGPUFamilyApple4` GPUs (A11 Bionic / M1 and later). Alpha-blended content renders correctly in `forward`, `forwardPlus`, and `deferredGeometry` without requiring CPU depth sorting. On unsupported hardware, `.alpha` falls back to classic hardware alpha blending (order-dependent).

### Behavior

| Blend mode | Internal path | Notes |
|---|---|---|
| `disabled` | Opaque | Existing behavior |
| `alpha` | Apple image-block alpha OIT | Apple4+ only; unsupported hardware falls back to classic alpha |
| `additive` | Classic hardware blending | Always order-dependent; drawn after alpha OIT |
| `subtract` | Classic hardware blending | Always order-dependent; drawn after alpha OIT |
| `custom` | Classic hardware blending | Always order-dependent; drawn after alpha OIT |


### Notes

- Alpha OIT writes only to the `color` attachment. Transparent alpha materials still do not contribute to `albedo`, `normals`, `pbr`, `velocity`, or `emissive`.
- Bucket order is fixed: `opaque → alpha OIT → classic transparent`. Classic transparent draws always appear over resolved alpha-OIT content regardless of `renderOrder`.
- Custom `SourceMaterial` shaders can opt into alpha OIT by defining `SATIN_ALPHA_OIT_ENABLED`, including `FragmentOutput.metal`, and returning `FragmentOutput` through `buildColorFragmentOutput(...)`.

## Point Geometry Rendering

All core materials now support point primitive rendering. Set `geometry.primitiveType = .point` on any mesh — no material swap required.

### API

Every material gains a `pointSize: Float` property (default `1.0`):

```swift
let mesh = Mesh(context: context, geometry: myGeo, material: BasicColorMaterial(context: context))
mesh.geometry.primitiveType = .point
mesh.material.pointSize = 8.0
```

### Supported Materials

| Material | Opt-in required | Notes |
|---|---|---|
| `BasicColorMaterial` | No | Solid color points |
| `BasicTextureMaterial` | No | Samples texture at vertex UV |
| `DepthMaterial` | No | Depth-encoded points |
| `UVColorMaterial` | No | UV-as-color points |
| `NormalColorMaterial` | No | Normal-as-color points |
| `StandardMaterial` | No | Full PBR — each point lit by its vertex normal |
| `PhysicalMaterial` | No | Full advanced PBR — inherits from Standard |

> For circular/masked points with per-fragment UV control, `BasicPointMaterial` remains the dedicated option.

`[[point_size]]` is ignored by the Metal rasterizer for non-point primitives, so all existing triangle rendering is unaffected. `pointSize` serializes automatically via the `ParameterGroup` Codable path — no migration needed.

## Text Rendering

Satin 2.0 gets the now open source SLUG rendering API ported from Warren Moore’s MetalSlug example. 

This is a great option to replace 1d SDF surface text rendering. See `SlugTextMesh` `SlugTextGeometry` `SlugTextMaterial` and `SlugFontAtlas` or the example `SlugTextRenderer`

## Performance Improvements

Satin 2.0 replaces some protocol-based types with concrete base classes on performance-critical paths, eliminating Swift Protocol Witness Table overhead.

Satin 2.0 adopts `CAMetalDisplayLink` on our new Mac based views, which removes some overhead of CAMetalDrawable creation. 

Internally to our main `RenderEncoder` class, we remove some cases of temporary array creation, optimize object hashing, and optimize some dictionaries and keys for pass management. 

Model loading now collapses object hierarchies which do not have meshes, reducing the graph size / object traversal and matrix calculations needed for rendering larger more complicated models substantially. 

## Render Packets

Satin 2.0 records each draw into plain-data render packets and encodes them per pass, in place of objects encoding themselves into the live encoder. See [MIGRATION.md](MIGRATION.md) for every API change.

* Drawing takes the frame being drawn (`draw(frame:…)`) and throws on a mismatched or misused submission. Renderers' `update(frame:)` overrides must call `super` first.
* Rendering a scene more than once a frame uses one `SubmissionBuilder` with a `record(scene:)` per iteration, replacing repeated encoding; `RenderSubmission` and `draw(submission:)` are gone. Each record snapshots its transforms, uniforms, instances and joint palettes.
* Motion vectors are tracked per occurrence of an object, so iterated and recorded draws get correct velocity.
* Customisation goes through `draw(in:)` on renderables, materials and geometry, recording typed bindings and draws (vertex, fragment, object and mesh stage buffers, tessellation factors, patch and mesh-threadgroup draws); `preDraw`, `onBind` and custom command closures are gone.
* Recorded work is self-contained: values, frame-arena slices and Metal resources. `retainUntilCompleted(_:)` is gone, and completion never touches a scene object.
* `Shadow.needsUpdate` clears when the shadow's passes are recorded; `RenderEncoder.abandon(_:)` releases sealed work that will never be encoded and marks its shadows dirty again.
* `RenderEncoderState` drops its pass-state restore machinery (`invalidate()` and the other `begin` variants).
* GPU work per frame goes through `encode(in: EncodingContext)`, writing to per-frame arena slices so repeated encodes never overwrite each other.

## Model Loading

* Meshes loaded from one asset share a material when their source materials are identical, and each texture loads once per set of loading options.
* Culling follows the asset's sidedness instead of drawing back faces everywhere; mirrored meshes keep their winding correct.
* `mergeStaticMeshes` (off by default) joins loaded meshes that draw exactly alike (one material, cull mode, vertex layout and world transform; opaque and static) into one mesh each, copying vertices as they are: fewer draws, the same pixels. Merging stays within each cell of a grid over the model (`mergeCells` along its longest side, 4 by default), by the centre of each mesh's bounds, which keeps merged meshes mostly local so culling can skip more of them.

## Transform Revisions

* Transform changes no longer push through the scene graph via Combine. Objects carry revisions; world matrices, bounds, camera views and light data validate when read. Moving a parent costs nothing until something reads its descendants.
* Removed the per-object Combine subjects that had no subscribers, and `@Published` from camera properties, which cost key-path and metadata lookups on every access.
* Parent and container links, and the subscriptions meshes, materials, posed geometries and parameter groups hold on their sources, are checked `unowned` instead of `weak`, so the objects a frame retains most no longer take the slow, side-table retain path. A parent clears its children's links as it lets them go and as it deallocates; assigning `children` now also clears the parent of each child it removes.

## Culling and Shadow Recording

* Passes skip renderables whose world bounds are wholly outside their views: colour views, shadow cameras and each point-light face. `Renderable.frustumCulled` (default `true`) opts out, for shaders that draw beyond the geometry's bounds.
* Shadows record each caster once for every shadow pass of the frame (all lights, a point light's six faces each) instead of once per pass, and each pass encodes it as its own view.
* `ParameterGroup.structureRevision` advances when parameters are added, removed or replaced; `StandardMaterial` uses it to write the environment intensity and texture transforms the renderer sets every frame without a lookup by name.

## Post-Processing

* `PostProcessEncoder` no longer creates and resizes a `RenderEncoder` it never drew with. Settings that were made on that encoder, and so ignored (`ARBloomRenderer`'s and `ARCompositor`'s load actions, `ARBackgroundEncoder`'s clear colour and texture), now apply to the pass that draws.

## Bug Fixes

* Fix a bug in text tessellation, improving some edge cases with certain fonts not rendering correctly
* Fix a bug with Parametric Geometry having reversed normals
* Fix bug with anisotropic rendering
* Fix a bug with some UV’s in geometry generators
* Add texture matrix support for all materials which consume textures.

## Frame contract correctness

- Frame-arena and immutable compute-input allocation failures now throw `GPUError.allocationFailed`.
  Recording/preparation hooks and compute encoding propagate failures; owned encoders close on error,
  partial recordings return their storage, and pending preparation keeps its arena memory alive.
- Asynchronous IBL scene loading now requires a Result completion callback, reporting preparation
  errors or success after GPU completion.


- Preserve captured point-shadow reach and cull recorded casters outside it, matching root casters.

* Bind tessellation factors only after successful preparation. Skip draws without valid factors and retry freezes after missing pipelines or allocation failures.
* Preserve GPU writes to registered compute buffers. Snapshot only reflected read-only inputs; writable or unknown-access buffers bind their original storage. Release the processor's command-buffer context after encoding.
* Keep renderer frame permits until the final command-buffer segment completes, including MPS continuation. Return an admission slot if command-buffer creation fails.
* Copy large encoder-only compute inputs rather than allowing later ring updates to overwrite dispatch contents.
