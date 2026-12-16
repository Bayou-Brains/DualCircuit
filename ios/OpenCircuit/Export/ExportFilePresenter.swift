import SwiftUI
import UIKit

/// Hands a finished export file to the wearer (build 116).
///
/// Before this, every export put a `UIActivityViewController` inside a SwiftUI `.sheet` whose
/// `isPresented` lived in the screen's own state. Any re-render that rebuilt that state (the Profile
/// section's 30-second timer, a link-state change on Device Info, a sync finishing) could take the sheet
/// down while the wearer was still choosing where the file goes, and the share sheet's own "Save to
/// Files" opened on top of a sheet that was already leaving.
///
/// Now the file gets a small screen of its own, presented by UIKit over whatever is on top, so no
/// SwiftUI state change can dismiss it. It stays up until the wearer taps Done (or swipes it away) and
/// offers both a direct "Save to Files" (`UIDocumentPickerViewController` in export mode) and the system
/// share sheet, as many times as they like. The temporary file is never deleted here.
@MainActor
enum ExportFilePresenter {

    /// Show `url`'s screen. `onFinish` runs once, when the screen closes, with whether the file was
    /// saved or shared at least once (a cancelled picker or share does not count).
    static func present(_ url: URL, onFinish: ((Bool) -> Void)? = nil) {
        let model = ExportFileModel(url: url, onFinish: onFinish)
        present(model, attempt: 0)
    }

    private static func present(_ model: ExportFileModel, attempt: Int) {
        guard let top = topViewController() else { model.finish(); return }
        // A sheet that is still animating away can't present; try again shortly rather than dropping
        // the file on the floor.
        if top.isBeingDismissed || top.isBeingPresented, attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { present(model, attempt: attempt + 1) }
            return
        }
        let host = UIHostingController(rootView: ExportFileSheet(model: model))
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        host.presentationController?.delegate = model
        model.host = host
        top.present(host, animated: true)
    }

    /// The view controller on top of the key window, the one a new presentation has to come from.
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// The file screen's state and the UIKit delegates. Retained by the screen's view for as long as it
/// is on screen, which is also what keeps the document picker's (weak) delegate alive.
@MainActor
final class ExportFileModel: NSObject, ObservableObject, UIDocumentPickerDelegate,
                             UIAdaptivePresentationControllerDelegate {
    let url: URL
    private var onFinish: ((Bool) -> Void)?
    weak var host: UIViewController?

    @Published var status: String?
    @Published private(set) var delivered = false

    init(url: URL, onFinish: ((Bool) -> Void)?) {
        self.url = url
        self.onFinish = onFinish
    }

    var fileName: String { url.lastPathComponent }

    var fileSize: String? {
        guard let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    func saveToFiles() {
        guard let host else { return }
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = self
        host.present(picker, animated: true)
    }

    func share() {
        guard let host else { return }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { [weak self] _, completed, _, _ in
            Task { @MainActor in
                guard let self, completed else { return }
                self.delivered = true
                self.status = String(localized: "Shared.")
            }
        }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = host.view
            popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
        }
        host.present(controller, animated: true)
    }

    func done() {
        host?.dismiss(animated: true)
        finish()
    }

    /// Runs `onFinish` exactly once.
    func finish() {
        let callback = onFinish
        onFinish = nil
        callback?(delivered)
    }

    // MARK: UIDocumentPickerDelegate

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor in
            self.delivered = true
            self.status = urls.first.map { String(localized: "Saved to \($0.deletingLastPathComponent().lastPathComponent).") }
                ?? String(localized: "Saved to Files.")
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}

    // MARK: UIAdaptivePresentationControllerDelegate

    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor in self.finish() }
    }
}

/// The file screen: what the file is, Save to Files, Share, Done.
struct ExportFileSheet: View {
    @ObservedObject var model: ExportFileModel

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "doc.text")
                    .font(.system(size: 40))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 8)
                VStack(spacing: 4) {
                    Text(model.fileName)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    if let size = model.fileSize {
                        Text(size).font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 10) {
                    Button {
                        model.saveToFiles()
                    } label: {
                        Label("Save to Files", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        model.share()
                    } label: {
                        Label("Share…", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                if let status = model.status {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }
                Text("This stays open until you tap Done, so you can save the file and share it as many times as you like.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("Your file is ready")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { model.done() }
                }
            }
        }
    }
}
