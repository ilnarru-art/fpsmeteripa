import SwiftUI
import AVFoundation

@main
struct ScreenMeterApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var meter = Meter()
    @State private var showHelp = false

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Preview(session: meter.session)
                if let photo = meter.photo {
                    Color.black
                    Image(uiImage: photo).resizable().scaledToFit()
                        .onTapGesture { meter.photo = nil }
                }
                Rectangle().stroke(.yellow, lineWidth: 2).frame(width: 140, height: 140)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))

            Text(meter.result)
                .font(.title2.bold())
                .multilineTextAlignment(.center)

            Text("Держите телефон неподвижно. Для «Гц окна» водите окно мышкой через жёлтый квадрат.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button("Гц по TestUFO (снимок)") { meter.photo = nil; showHelp = true }
                .buttonStyle(.borderedProminent)
                .disabled(meter.busy)

            HStack {
                Button("FPS видео") { meter.measure(.fps) }
                Button("Гц окна") { meter.measure(.motion) }
                Button("Мерцание") { meter.measure(.flicker) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(meter.busy)

            Text("Мерцание не всегда равно частоте экрана. Замер мерцания длится около 7 секунд.")
                .font(.caption2).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .sheet(isPresented: $showHelp) { help }
        .onAppear { meter.start() }
    }

    private var help: some View {
        let url = URL(string: "https://www.testufo.com/frameskipping")!
        return VStack(alignment: .leading, spacing: 16) {
            Text("Как замерить Гц").font(.title2.bold())
            Text("1. На проверяемом компьютере или ТВ откройте страницу:")
            Link("testufo.com/frameskipping", destination: url).font(.headline)
            ShareLink("Отправить ссылку", item: url)
            Text("2. Разверните на весь экран (на ПК клавиша F11).")
            Text("3. Поставьте айфон неподвижно, чтобы были видны все квадраты.")
            Text("4. Сделайте снимок, посчитайте горящие квадраты и умножьте на 10. Например, 6 квадратов = 60 Гц.")
            Spacer()
            Button("Сделать снимок") { showHelp = false; meter.measure(.photo) }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
            Button("Отмена") { showHelp = false }
                .frame(maxWidth: .infinity)
        }
        .padding(24)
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
