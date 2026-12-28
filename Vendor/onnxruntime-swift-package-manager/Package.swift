// swift-tools-version: 5.9
// Microsoft ONNX Runtime 1.24.2. See LICENSE and LICENSE.runtime.
import PackageDescription
let package = Package(
    name: "onnxruntime",
    platforms: [.macOS(.v14)],
    products: [.library(name: "onnxruntime", type: .static, targets: ["OnnxRuntimeBindings"])],
    targets: [
        .binaryTarget(name: "onnxruntime", path: "onnxruntime.zip"),
        .target(name: "OnnxRuntimeBindings", dependencies: ["onnxruntime"], path: "objectivec",
                exclude: ["ReadMe.md", "format_objc.sh", "ort_checkpoint.mm", "ort_checkpoint_internal.h",
                          "ort_training_session_internal.h", "ort_training_session.mm", "include/ort_checkpoint.h",
                          "include/ort_training_session.h", "include/onnxruntime_training.h"],
                cxxSettings: [.define("SPM_BUILD")])
    ],
    cxxLanguageStandard: .cxx17
)
