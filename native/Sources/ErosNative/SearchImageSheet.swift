import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import ErosCore
import ErosNetworking
import ErosServices

struct SearchImageSheet: View {
    let scope: SessionScope
    let service: ImageSearchService
    let isCurrent: @MainActor () -> Bool
    let onFound: @MainActor (GalleryImageSearch) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Selection?
    @State private var photo: SearchPhoto?
    @State private var sending: UUID?
    @State private var failure: String?
    @State private var outcomeUnknown = false

    private struct Selection {
        let id = UUID()
        let item: PhotosPickerItem
    }

    private var pickerSelection: Binding<PhotosPickerItem?> {
        Binding {
            selection?.item
        } set: { item in
            guard isCurrent(), sending == nil else { return }
            selection = item.map { Selection(item: $0) }
            photo = nil
            failure = nil
            outcomeUnknown = false
        }
    }

    var body: some View {
        let pickerTitle = photo == nil ? "选择图片" : "重选图片"
        NavigationStack {
            Form {
                Section {
                    PhotosPicker(selection: pickerSelection, matching: .images, preferredItemEncoding: .current) {
                        Label(pickerTitle, systemImage: "photo")
                    }
                    .disabled(sending != nil)
                    if let preview = photo?.preview {
                        Image(decorative: preview, scale: 1, orientation: .up)
                            .resizable().scaledToFit().frame(maxHeight: 180)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel("选中的图片")
                    }
                    if sending != nil {
                        ProgressView("正在搜索…")
                    } else if selection != nil && photo == nil && failure == nil {
                        ProgressView("正在读取图片…")
                    }
                    if let failure { Text(failure).foregroundStyle(.secondary) }
                } footer: {
                    Text("确认后将把选中的图片发送至当前站点，查找相似画廊。")
                }
            }
            .navigationTitle("图片搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(outcomeUnknown ? "重新上传" : "搜索") {
                        guard photo != nil, sending == nil, isCurrent() else { return }
                        failure = nil
                        sending = UUID()
                    }
                    .disabled(photo == nil || sending != nil)
                }
            }
        }
        .task(id: selection?.id) { await prepare(selection) }
        .task(id: sending) { await upload(sending) }
    }

    private func prepare(_ item: Selection?) async {
        guard let item else { return }
        defer {
            if selection?.id == item.id && photo == nil && failure == nil { selection = nil }
        }
        guard isCurrent() else { return }
        do {
            guard let picked = try await item.item.loadTransferable(type: SearchPhoto.self) else {
                throw ImageSearchError.unsupportedFormat
            }
            try Task.checkCancellation()
            guard item.id == selection?.id, isCurrent() else { return }
            photo = picked
        } catch {
            guard !Task.isCancelled, item.id == selection?.id, isCurrent() else { return }
            failure = switch error as? ImageSearchError {
            case .tooLarge: "图片超过 10 MiB，请选择较小的图片。"
            case .unsupportedFormat: "请选择 JPEG、PNG 或 WebP 图片。"
            default: "无法读取图片，请重选。"
            }
        }
    }

    private func upload(_ id: UUID?) async {
        guard let id else { return }
        defer {
            if sending == id { sending = nil }
        }
        guard let photo, isCurrent() else { return }
        do {
            let result = try await service.search(photo.upload, scope: scope)
            try Task.checkCancellation()
            guard id == sending else { return }
            guard isCurrent() else {
                outcomeUnknown = false
                failure = "已收到图片搜索回执，当前页面未能打开结果。"
                return
            }
            try onFound(result)
            selection = nil
            self.photo = nil
            dismiss()
        } catch {
            guard !Task.isCancelled, id == sending else { return }
            let appError = error as? AppError
            outcomeUnknown = error as? ImageSearchError == .outcomeUnknown
            failure = if outcomeUnknown {
                "网站未确认本次上传结果。可以返回，或明确选择重新上传。"
            } else {
                switch appError {
                case .authenticationRequired, .staleSession, .scopeMismatch:
                    "当前会话已失效，请返回并检查登录状态。"
                case .rateLimited: "网站请求太频繁，请稍后重试。"
                case .httpStatus(413): "网站拒绝了这张图片的大小，请重选。"
                case .httpStatus(415): "网站不支持这张图片的格式，请重选。"
                default: "无法完成图片搜索，请检查站点或重选图片。"
                }
            }
        }
    }
}

private struct SearchPhoto: Transferable {
    let upload: ImageSearchUpload
    let preview: CGImage

    static var transferRepresentation: some TransferRepresentation {
        // With the picker's current encoding, the generic image type can use the asset's own format.
        FileRepresentation(importedContentType: .image) { received in
            try read(received.file)
        }
    }

    private static func read(_ file: URL) throws -> SearchPhoto {
        // Read the original file for matching, and build a separate thumbnail for the preview.
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let data = try input.read(upToCount: ImageSearchUpload.maximumBytes + 1) ?? Data()
        let upload = try ImageSearchUpload(bytes: data)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
              ] as CFDictionary) else { throw ImageSearchError.unsupportedFormat }
        return SearchPhoto(upload: upload, preview: preview)
    }
}
