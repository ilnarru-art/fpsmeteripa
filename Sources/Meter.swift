import AVFoundation
import CoreImage
import UIKit

final class Meter: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Mode { case fps, motion, flicker, photo }

    @Published var result = "Готов к измерению"
    @Published var busy = false
    @Published var photo: UIImage?

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "meter")
    private var device: AVCaptureDevice?
    private var mode: Mode?          // только в queue
    private var times: [Double] = []
    private var frames: [[Float]] = []
    private var configured = false
    private var shots: [[UInt8]] = []
    private var shotSize = (w: 0, h: 0)
    private var firstPeak: Double?   // пик на 240 кадрах/с

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { return self.show("Нет доступа к камере. Разрешите его в Настройках.") }
            self.queue.async { self.configure() }
        }
    }

    private func configure() {
        guard !configured,
              let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: cam) else { return }

        // самый маленький формат с 240 кадрами/с
        let format = cam.formats
            .filter { $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 240 } }
            .min { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width <
                   CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
        guard let format else { return show("Эта камера не снимает 240 кадров/с") }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.setSampleBufferDelegate(self, queue: queue)

        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(output) { session.addOutput(output) }
        do {
            try cam.lockForConfiguration()
            cam.activeFormat = format
            cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 240)
            cam.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 240)
            cam.unlockForConfiguration()
        } catch {
            session.commitConfiguration()
            return show("Не удалось настроить камеру")
        }
        session.commitConfiguration()
        device = cam
        configured = true
        session.startRunning()
    }

    func measure(_ newMode: Mode) {
        busy = true
        photo = nil   // убираем старый снимок, чтобы снова было видно камеру
        result = "Измеряю, не двигайте телефон..."
        queue.async {
            guard self.configured else { return self.finish("Камера не готова") }
            self.firstPeak = nil
            self.shots = []
            self.setFrameRate(newMode == .photo ? 10 : 240)
            self.setExposure(newMode)
            // ждём, пока применится выдержка
            self.queue.asyncAfter(deadline: .now() + 1.0) {
                self.times = []
                self.frames = []
                self.mode = newMode
            }
        }
    }

    private func setFrameRate(_ fps: Int32) {
        guard let cam = device, (try? cam.lockForConfiguration()) != nil else { return }
        let duration = CMTime(value: 1, timescale: fps)
        // порядок важен: минимум не должен оказаться больше максимума
        if CMTimeCompare(duration, cam.activeVideoMaxFrameDuration) > 0 {
            cam.activeVideoMaxFrameDuration = duration
            cam.activeVideoMinFrameDuration = duration
        } else {
            cam.activeVideoMinFrameDuration = duration
            cam.activeVideoMaxFrameDuration = duration
        }
        cam.unlockForConfiguration()
    }

    private func setExposure(_ mode: Mode) {
        guard let cam = device, (try? cam.lockForConfiguration()) != nil else { return }
        defer { cam.unlockForConfiguration() }
        if mode == .photo {
            let longest = cam.activeFormat.maxExposureDuration
            let tenth = CMTime(value: 1, timescale: 10)
            cam.setExposureModeCustom(duration: CMTimeMinimum(tenth, longest),
                                      iso: cam.activeFormat.minISO, completionHandler: nil)
            return
        }
        // для мерцания выдержка короткая, для FPS обычная
        let seconds = mode == .flicker ? 1.0 / 2000 : 1.0 / 300
        let current = CMTimeGetSeconds(cam.exposureDuration)
        let iso = Float(Double(cam.iso) * current / seconds)
        let clamped = min(max(iso, cam.activeFormat.minISO), cam.activeFormat.maxISO)
        cam.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000),
                                  iso: clamped, completionHandler: nil)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let current = mode, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))

        if current == .photo {
            takeShot(pixels)
            return
        }

        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let data = base.assumingMemoryBound(to: UInt8.self)

        // сетка 48x48 в центре кадра
        let side = min(w, h) / 3
        var grid = [Float](repeating: 0, count: 48 * 48)
        for y in 0..<48 {
            for x in 0..<48 {
                let px = (w - side) / 2 + x * side / 48
                let py = (h - side) / 2 + y * side / 48
                grid[y * 48 + x] = Float(data[py * row + px])
            }
        }
        times.append(time)
        frames.append(grid)

        if time - times[0] >= 3 {
            mode = nil
            switch current {
            case .fps: finish(analyzeFPS())
            case .motion: finish(analyzeMotion())
            case .flicker: flickerStep()
            case .photo: break
            }
        }
    }

    // Ищем ритм, с которым перерисовывается движущееся окно.
    // Он не зависит от того, как быстро окно водят туда-сюда
    private func analyzeMotion() -> String {
        let means = frames.map { Double($0.reduce(0, +)) / Double($0.count) }
        if means.reduce(0, +) / Double(means.count) < 10 { return "Слишком темно" }

        var diffs: [Double] = []
        for i in 1..<frames.count {
            var sum = 0.0
            for j in 0..<frames[i].count {
                sum += abs((Double(frames[i][j]) - means[i]) - (Double(frames[i - 1][j]) - means[i - 1]))
            }
            diffs.append(sum / Double(frames[i].count))
        }
        if diffs.sorted()[diffs.count * 95 / 100] < 1.5 { return "Мало движения в квадрате" }
        guard let peak = findPeak(diffs, upTo: 120, from: 40) else {
            return "Ритм не найден, водите окно непрерывно"
        }
        if peak >= 119.5 { return "Вывод: около 120 Гц или выше" }
        return String(format: "Вывод ≈ %.0f Гц", peak)
    }

    // Несколько снимков с выдержкой 1/10 с: горящие квадраты перемещаются,
    // а всё остальное в кадре стоит на месте
    private func takeShot(_ pixels: CVPixelBuffer) {
        let exposure = device.map { CMTimeGetSeconds($0.exposureDuration) } ?? 0
        if abs(exposure - 0.1) > 0.005 {
            mode = nil
            return finish("Камера не смогла выставить выдержку 1/10 с")
        }

        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let data = base.assumingMemoryBound(to: UInt8.self)
        var copy = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w { copy[y * w + x] = data[y * row + x] }
        }
        shotSize = (w, h)
        shots.append(copy)

        if shots.count == 1 {
            let image = CIImage(cvPixelBuffer: pixels)
            if let cg = CIContext().createCGImage(image, from: image.extent) {
                let shot = UIImage(cgImage: cg, scale: 1, orientation: .right)
                DispatchQueue.main.async { self.photo = shot }
            }
        }
        if shots.count == 8 {
            mode = nil
            finish(countSquares())
            shots = []
        }
    }

    private func countSquares() -> String {
        var darkest = shots[0]
        for shot in shots.dropFirst() {
            for i in 0..<darkest.count where shot[i] < darkest[i] { darkest[i] = shot[i] }
        }
        let counts = shots.map { countLit($0, darkest) }.filter { $0 > 0 }.sorted()
        guard counts.count >= 4 else {
            return "Квадраты не найдены. Откройте тест и подойдите ближе"
        }
        let count = counts[counts.count / 2]
        if count > 12 { return "Более 120 Гц" }
        return "≈ \(count * 10) Гц"
    }

    // Считает примерно одинаковые прямоугольные пятна, появившиеся на снимке
    private func countLit(_ shot: [UInt8], _ darkest: [UInt8]) -> Int {
        let w = shotSize.w, h = shotSize.h
        var peaks = [Int](repeating: 0, count: 256)
        for i in 0..<shot.count { peaks[Int(shot[i] - darkest[i])] += 1 }
        // яркость горящего квадрата: верхние 200 точек
        var seen = 0, top = 255
        while top > 0 && seen + peaks[top] < 200 { seen += peaks[top]; top -= 1 }
        if top < 30 { return 0 }
        let threshold = UInt8(top / 2)

        var lit = (0..<shot.count).map { shot[$0] - darkest[$0] > threshold }
        var areas: [Int] = []
        var stack: [Int] = []
        for start in 0..<lit.count where lit[start] {
            lit[start] = false
            stack = [start]
            var area = 0
            var minX = w, maxX = 0, minY = h, maxY = 0
            while let i = stack.popLast() {
                let x = i % w, y = i / w
                area += 1
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                if x > 0 && lit[i - 1] { lit[i - 1] = false; stack.append(i - 1) }
                if x < w - 1 && lit[i + 1] { lit[i + 1] = false; stack.append(i + 1) }
                if y > 0 && lit[i - w] { lit[i - w] = false; stack.append(i - w) }
                if y < h - 1 && lit[i + w] { lit[i + w] = false; stack.append(i + w) }
            }
            let bw = maxX - minX + 1, bh = maxY - minY + 1
            if area >= 80 && area * 10 >= bw * bh * 6 && bw < bh * 3 && bh < bw * 3 {
                areas.append(area)
            }
        }
        // самая большая группа пятен близкого размера
        return areas.map { size in
            areas.filter { $0 * 10 >= size * 6 && $0 * 10 <= size * 15 }.count
        }.max() ?? 0
    }

    private func analyzeFPS() -> String {
        let means = frames.map { $0.reduce(0, +) / Float($0.count) }
        if means.reduce(0, +) / Float(means.count) < 10 { return "Слишком темно" }

        // вычитаем среднюю яркость, чтобы мерцание не считалось движением
        var diffs: [Float] = []
        for i in 1..<frames.count {
            var sum: Float = 0
            for j in 0..<frames[i].count {
                sum += abs((frames[i][j] - means[i]) - (frames[i - 1][j] - means[i - 1]))
            }
            diffs.append(sum / Float(frames[i].count))
        }
        let sorted = diffs.sorted()
        let low = sorted[sorted.count / 10]
        let high = sorted[sorted.count * 95 / 100]
        if high - low < 0.8 { return "Движение не обнаружено" }
        let threshold = low + (high - low) * 0.35

        var changes: [Double] = []
        for i in 0..<diffs.count where diffs[i] > threshold {
            let before = i > 0 ? diffs[i - 1] : 0
            let after = i + 1 < diffs.count ? diffs[i + 1] : 0
            if diffs[i] >= before && diffs[i] > after { changes.append(times[i + 1]) }
        }
        guard changes.count > 5 else { return "Слишком мало смен кадра" }
        let fps = Double(changes.count - 1) / (changes.last! - changes.first!)
        return String(format: "≈ %.0f FPS", fps)
    }

    // Два замера (240 и 200 кадров/с): частоты выше половины кадровой
    // "отражаются" по-разному, так их можно отличить от низких
    private func flickerStep() {
        let means = frames.map { Double($0.reduce(0, +)) / Double($0.count) }
        if means.reduce(0, +) / Double(means.count) < 10 { return finish("Слишком темно") }

        guard let first = firstPeak else {
            guard let peak = findPeak(means, upTo: 120) else { return finish("Мерцание не определено") }
            firstPeak = peak
            setFrameRate(200)
            queue.asyncAfter(deadline: .now() + 0.5) {
                self.times = []
                self.frames = []
                self.mode = .flicker
            }
            return
        }
        guard let second = findPeak(means, upTo: 100) else { return finish("Мерцание не определено") }

        // какая настоящая частота объясняет оба замера
        for freq in [first, 240 - first, 240 + first] {
            let rest = freq.truncatingRemainder(dividingBy: 200)
            if abs(min(rest, 200 - rest) - second) <= 1.5 {
                if freq >= 119.5 { return finish("Мерцание: больше 119 Гц") }
                return finish(String(format: "Мерцание ≈ %.0f Гц", freq))
            }
        }
        finish("Мерцание не определено")
    }

    private func findPeak(_ means: [Double], upTo limit: Double, from start: Double = 20) -> Double? {
        let average = means.reduce(0, +) / Double(means.count)
        var powers: [(freq: Double, power: Double)] = []
        for freq in stride(from: start, through: limit, by: 0.5) {
            var re = 0.0, im = 0.0
            for i in 0..<means.count {
                let phase = 2 * Double.pi * freq * (times[i] - times[0])
                re += (means[i] - average) * cos(phase)
                im += (means[i] - average) * sin(phase)
            }
            powers.append((freq, re * re + im * im))
        }
        let peak = powers.max { $0.power < $1.power }!
        let median = powers.map { $0.power }.sorted()[powers.count / 2]
        let amplitude = 2 * peak.power.squareRoot() / Double(means.count)
        if amplitude / average < 0.01 || peak.power < median * 20 { return nil }
        return peak.freq
    }

    private func finish(_ text: String) {
        setFrameRate(240)
        if let cam = device, (try? cam.lockForConfiguration()) != nil {
            cam.exposureMode = .continuousAutoExposure
            cam.unlockForConfiguration()
        }
        show(text)
    }

    private func show(_ text: String) {
        DispatchQueue.main.async {
            self.result = text
            self.busy = false
        }
    }
}
