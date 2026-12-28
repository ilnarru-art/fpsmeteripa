import SwiftUI
import AVFoundation

@main
struct ScreenMeterApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var meter = Meter()

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Preview(session: meter.session)
                Rectangle().stroke(.yellow, lineWidth: 2).frame(width: 140, height: 140)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))

            Text(meter.result)
                .font(.title2.bold())
                .multilineTextAlignment(.center)

            Text("Жёлтый квадрат наведите на экран и держите телефон неподвижно до конца замера.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack {
                Button("FPS видео") { meter.measure(.fps) }
                Button("Мерцание, Гц") { meter.measure(.flicker) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(meter.busy)

            Text("Мерцание не всегда равно частоте экрана. Замер мерцания длится около 7 секунд.")
                .font(.caption2).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .onAppear { meter.start() }
    }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
