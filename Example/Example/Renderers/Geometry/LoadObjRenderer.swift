//
//  RenderEncoder.swift
//  Obj-macOS
//
//  Created by Reza Ali on 5/23/20.
//  Copyright © 2020 Hi-Rez. All rights reserved.
//

import Metal
import MetalKit
import ModelIO

import Satin

final class LoadObjRenderer: BaseRenderer {
    override var modelsURL: URL { sharedAssetsURL.appendingPathComponent("Models") }

    lazy var scene = Object(context: defaultContext, label: "Scene")
    lazy var camera = PerspectiveCamera(context: defaultContext, position: [0.0, 0.0, 9.0], near: 0.001, far: 100.0)
    lazy var cameraController = PerspectiveCameraController(camera: camera, view: metalView)
    lazy var renderer = RenderEncoder(context: defaultContext)

    override func setup() throws {
        loadOBJ(url: modelsURL.appendingPathComponent("Suzanne").appendingPathComponent("Suzanne.obj"))

        #if os(visionOS)
        renderer.setClearColor(.zero)
        metalView.backgroundColor = .clear
        #endif
    }

    func loadOBJ(url: URL) {
        let asset = MDLAsset(url: url, vertexDescriptor: SatinModelIOVertexDescriptor(), bufferAllocator: MTKMeshBufferAllocator(device: device))
        lazy var geometry = Geometry(context: defaultContext)
        let material = BasicDiffuseMaterial(context: defaultContext, hardness: 0.0)
        material.ambient = 0.15
        lazy var mesh = Mesh(context: defaultContext, geometry: geometry, material: material)
        mesh.label = "Suzanne"

        let object0 = asset.object(at: 0)
        if let objMesh = object0 as? MDLMesh {
            objMesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.0)

            let vertexBuffer = objMesh.vertexBuffers[VertexBufferIndex.Vertices.rawValue]
            let interleavedBuffer = InterleavedBuffer(
                index: .Vertices,
                data: vertexBuffer.map().bytes,
                stride: vertexBuffer.length / objMesh.vertexCount,
                count: objMesh.vertexCount,
                source: vertexBuffer
            )

            var offset = 0
            try! geometry.addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .position)
            offset += MemoryLayout<Float>.size * 4
            try! geometry.addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .normal)
            offset += MemoryLayout<Float>.size * 4
            try! geometry.addAttribute(Float2InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .texcoord)

            guard let submeshes = objMesh.submeshes, let first = submeshes.firstObject, let sub: MDLSubmesh = first as? MDLSubmesh else { return }

            let indexBuffer = sub.indexBuffer(asIndexType: .uInt32)
            geometry.setElements(
                ElementBuffer(
                    type: .uint32,
                    data: indexBuffer.map().bytes,
                    count: sub.indexCount,
                    source: indexBuffer
                )
            )
        }

        mesh.scale = simd_float3(repeating: 2.0)
        scene.add(mesh)
    }

    override func update(frame: FrameTime) throws {
        try super.update(frame: frame)

        cameraController.update(frame: frame)
    }

    override func draw(renderPassDescriptor: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) throws {
        try renderer.draw(
            frame: frameTime,
            renderPassDescriptor: renderPassDescriptor,
            commandBuffer: commandBuffer,
            scene: scene,
            camera: camera
        )
    }

    override func resize(size: (width: Float, height: Float), scaleFactor _: Float) {
        camera.aspect = size.width / size.height
        renderer.resize(size)
    }

    #if os(macOS)
    override func mouseDown(with event: NSEvent) {
        let pt = normalizePoint(metalView.convert(event.locationInWindow, from: nil), metalView.frame.size)
        let results = raycast(camera: camera, coordinate: pt, object: scene)
        for result in results {
            print(result.object.label)
            print(result.position)
        }
    }

    #elseif os(iOS)
    override func touchesBegan(_ touches: Set<UITouch>, with _: UIEvent?) {
        if let first = touches.first {
            let point = first.location(in: metalView)
            let size = metalView.frame.size
            let pt = normalizePoint(point, size)
            let results = raycast(camera: camera, coordinate: pt, object: scene)
            for result in results {
                print(result.object.label)
                print(result.position)
            }
        }
    }
    #endif

    func normalizePoint(_ point: CGPoint, _ size: CGSize) -> simd_float2 {
        #if os(macOS)
        return 2.0 * simd_make_float2(Float(point.x / size.width), Float(point.y / size.height)) - 1.0
        #else
        return 2.0 * simd_make_float2(Float(point.x / size.width), 1.0 - Float(point.y / size.height)) - 1.0
        #endif
    }
}
