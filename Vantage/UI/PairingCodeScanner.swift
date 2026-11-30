#if os(iOS)
import SwiftUI
import VantageCore
import Vision
import VisionKit

/// Add Computer → Scan Pairing QR Code: the camera reads the QR code Casement Host shows and hands
/// back the pairing link, inside Casement, so the link can't go to another app that claims the
/// `vantage://` scheme (as the Camera app's banner could). iPhone and iPad with a camera only
/// (`isAvailable`); the camera runs only while this is on screen.
struct PairingCodeScanner: View {
    let onScan: (PairingLink) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    var body: some View {
        NavigationStack {
            ScannerView { link in
                onScan(link)
                dismiss()
            }
            .ignoresSafeArea()
            .navigationTitle("Scan Pairing QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private struct ScannerView: UIViewControllerRepresentable {
        let onScan: (PairingLink) -> Void

        func makeUIViewController(context: Context) -> DataScannerViewController {
            let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                                    isHighlightingEnabled: true)
            scanner.delegate = context.coordinator
            try? scanner.startScanning()
            return scanner
        }

        func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

        static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
            scanner.stopScanning()
        }

        func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let onScan: (PairingLink) -> Void
            private var done = false
            init(onScan: @escaping (PairingLink) -> Void) { self.onScan = onScan }

            func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
                guard !done else { return }
                for case .barcode(let code) in items {
                    // Only Casement's own pairing links; any other QR code is ignored.
                    guard let text = code.payloadStringValue, let link = PairingLink(text: text) else { continue }
                    done = true
                    scanner.stopScanning()
                    Haptics.play(.success)
                    onScan(link)
                    return
                }
            }
        }
    }
}
#endif
