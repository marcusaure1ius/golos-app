# ONNX Runtime 1.24.2

Манифест ссылается на локальный архив для macOS. В CI проверяется SHA-256 из SHA256SUMS. Для обновления используйте официальный исходный архив и сумму из манифеста Microsoft.

* Обёртка Objective-C взята из microsoft/onnxruntime-swift-package-manager на коммите b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2. Сохранены исходники и лицензия MIT. Тесты и документация пакета исключены.
* Исходный pod-archive-onnxruntime-c-1.24.2.zip из кэша SwiftPM имеет SHA-256 f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54. Из onnxruntime.xcframework оставлена только папка macos-arm64_x86_64 и соответствующая запись AvailableLibraries в Info.plist. При упаковке необходимо сохранять символьные ссылки (zip -ryX). Лицензия находится в LICENSE.runtime.
