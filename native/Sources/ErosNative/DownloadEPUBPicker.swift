import SwiftUI
import UIKit

struct DownloadEPUBPicker: UIViewControllerRepresentable {
    let url: URL
    var finished: () -> Void

    func makeCoordinator() -> Delegate { Delegate(finished: finished) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Delegate: NSObject, UIDocumentPickerDelegate {
        let finished: () -> Void

        init(finished: @escaping () -> Void) { self.finished = finished }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
    }
}
