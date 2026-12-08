import AppKit
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Modo genérico: qualquer PDF (uma etiqueta por página) ou imagem (PNG, JPG,
/// HEIC, TIFF, GIF, BMP…, uma etiqueta). Não confere códigos: serve para
/// documentos, textos e etiquetas prontas. Regra de tamanho, pelo tamanho
/// físico da página (PDF: crop box; imagem: DPI gravado no arquivo, ou 72):
///  a) cabe em pé em 100 x 150 mm: tamanho real (100%), sem girar, encostada no
///     topo e centralizada na horizontal;
///  b) só cabe deitada: girada 90° (topo da página à esquerda da etiqueta),
///     tamanho real, encostada no topo e centralizada na horizontal;
///  c) não cabe de jeito nenhum: girada se for deitada e reduzida para caber
///     inteira com margem de 1,5 mm, centralizada nas duas direções.
/// Nos casos a e b não há margem: o tamanho real vale mais que a folga.
enum GenericPrint {
    static let marginDots: CGFloat = 12   // 1,5 mm em volta (só no caso c)
    /// Folga para arredondamentos: 100 mm em pontos PDF não dá exato.
    private static let fitToleranceDots: CGFloat = 0.4
    /// Pontos da etiqueta por ponto PDF (1 pt = 25,4/72 mm, 8 pontos por mm).
    private static let dotsPerPoint = Label.dotsPerMM * 25.4 / 72

    /// Uma página a imprimir, medida em pontos PDF (1/72 pol).
    private struct Source {
        let width: CGFloat
        let height: CGFloat
        /// Desenha a página inteira em (0, 0, width, height).
        let draw: (CGContext) -> Void
    }

    enum GenericError: LocalizedError {
        case unreadableImage
        var errorDescription: String? { "Não consegui abrir este arquivo como imagem." }
    }

    /// Imagens (qualquer UTType.image) vão sempre para o modo genérico.
    static func isImage(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .image) ?? false
    }

    /// Bitmaps prontos, um por página (ou um só, para imagem), com uma descrição curta.
    static func pages(url: URL) throws -> [(bitmap: LabelBitmap, notes: String)] {
        try sources(url: url).map { source in
            guard let rendered = render(source) else { throw LabelError.renderFailed }
            return (LabelBitmap(gray: rendered.gray, threshold: Tuning.blackThreshold), rendered.notes)
        }
    }

    /// Para a janela do app: mesmas páginas, no formato da tela de escolha.
    static func prepare(url: URL) throws -> [PreparedPage] {
        try pages(url: url).enumerated().map { i, page in
            PreparedPage(number: i + 1, kind: .generic, problem: nil, sourceCodes: [], bitmap: page.bitmap, details: page.notes)
        }
    }

    // MARK: Leitura

    private static func sources(url: URL) throws -> [Source] {
        if isImage(url) { return [try imageSource(url: url)] }
        guard let doc = PDFDocument(url: url), let cg = doc.documentRef else { throw LabelError.unreadable }
        guard !doc.isLocked else { throw LabelError.locked }
        guard cg.numberOfPages > 0 else { throw LabelError.empty }
        return try (1...cg.numberOfPages).map { n in
            guard let page = cg.page(at: n) else { throw LabelError.renderFailed }
            let g = PageGeometry(page)
            return Source(width: g.width, height: g.height, draw: g.drawWhole(in:))
        }
    }

    /// Imagem já na orientação EXIF; tamanho físico pelo DPI do arquivo (72 se não houver).
    private static func imageSource(url: URL) throws -> Source {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
            throw GenericError.unreadableImage
        }
        let index = CGImageSourceGetPrimaryImageIndex(src)
        let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] ?? [:]
        func number(_ key: CFString) -> CGFloat? {
            guard let v = (props[key] as? NSNumber)?.doubleValue, v > 0 else { return nil }
            return CGFloat(v)
        }
        guard let pw = number(kCGImagePropertyPixelWidth), let ph = number(kCGImagePropertyPixelHeight) else {
            throw GenericError.unreadableImage
        }
        var dpiX = number(kCGImagePropertyDPIWidth) ?? number(kCGImagePropertyDPIHeight) ?? 72
        var dpiY = number(kCGImagePropertyDPIHeight) ?? dpiX
        // Orientações 5 a 8 trocam largura e altura.
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) { swap(&dpiX, &dpiY) }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(pw, ph)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, index, options as CFDictionary) else {
            throw GenericError.unreadableImage
        }
        let width = CGFloat(image.width) * 72 / dpiX
        let height = CGFloat(image.height) * 72 / dpiY
        return Source(width: width, height: height) { ctx in
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: Render

    private static func render(_ p: Source) -> (gray: GrayImage, notes: String)? {
        let ss = Tuning.supersample
        let w = Label.widthDots * ss, h = Label.heightDots * ss
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        // Daqui em diante, unidades em pontos da etiqueta, origem embaixo à esquerda.
        ctx.scaleBy(x: CGFloat(ss), y: CGFloat(ss))

        let labelW = CGFloat(Label.widthDots), labelH = CGFloat(Label.heightDots)
        let realW = p.width * dotsPerPoint, realH = p.height * dotsPerPoint
        let tol = fitToleranceDots
        let rotate: Bool, actualSize: Bool
        if realW <= labelW + tol, realH <= labelH + tol {
            (rotate, actualSize) = (false, true)            // a) em pé, 100%
        } else if realH <= labelW + tol, realW <= labelH + tol {
            (rotate, actualSize) = (true, true)             // b) girada, 100%
        } else {
            (rotate, actualSize) = (p.width > p.height, false)  // c) reduzida
        }
        let effW = rotate ? p.height : p.width
        let effH = rotate ? p.width : p.height
        let m = marginDots
        let s = actualSize ? dotsPerPoint : min((labelW - 2 * m) / effW, (labelH - 2 * m) / effH)
        let dw = effW * s, dh = effH * s
        // a/b: x em ponto inteiro (bordas nítidas) e encostada no topo; c: centro.
        let x0 = actualSize ? ((labelW - dw) / 2).rounded() : (labelW - dw) / 2
        let y0 = actualSize ? labelH - dh : (labelH - dh) / 2
        ctx.translateBy(x: x0, y: y0)
        if rotate {
            // Topo da página fica à esquerda da etiqueta.
            ctx.translateBy(x: dw, y: 0)
            ctx.rotate(by: .pi / 2)
        }
        ctx.scaleBy(x: s, y: s)
        p.draw(ctx)

        let how = actualSize ? "tamanho real" : String(format: "escala %.0f%%", s / dotsPerPoint * 100)
        let notes = String(format: "%@%@, %.1f x %.1f mm, %.0f x %.0f pontos em x %.0f, y %.0f (do topo)",
                           how, rotate ? ", girada 90°" : "", dw / Label.dotsPerMM, dh / Label.dotsPerMM,
                           dw, dh, x0, max(0, labelH - y0 - dh))

        guard let data = ctx.data else { return nil }
        let src = data.bindMemory(to: UInt8.self, capacity: w * h)
        var out = [UInt8](repeating: 255, count: Label.widthDots * Label.heightDots)
        for y in 0..<Label.heightDots {
            for x in 0..<Label.widthDots {
                var sum = 0
                for dy in 0..<ss {
                    let row = (y * ss + dy) * w + x * ss
                    for dx in 0..<ss { sum += Int(src[row + dx]) }
                }
                out[y * Label.widthDots + x] = UInt8(sum / (ss * ss))
            }
        }
        return (GrayImage(width: Label.widthDots, height: Label.heightDots, pixels: out), notes)
    }

    // MARK: Linha de comando

    /// --generico-simular arquivo pasta: gera PNG e TSPL sem Bluetooth (PDF ou imagem).
    static func simulate(path: String, folder: String) -> Int32 {
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            for (i, page) in try pages(url: URL(fileURLWithPath: path)).enumerated() {
                try page.bitmap.writePNG(to: out.appendingPathComponent("p\(i + 1).png"))
                try TSPL.job(for: page.bitmap).write(to: out.appendingPathComponent("p\(i + 1).tspl"))
                log("página \(i + 1) pronta: \(page.notes)")
            }
            return 0
        } catch {
            log("erro: \(error.localizedDescription)")
            return 2
        }
    }

    /// --generico arquivo: imprime todas as páginas (PDF) ou a imagem via BLE e encerra.
    /// Rodar com `open -a "Etiquetadora" --args --generico arquivo`, para o
    /// macOS usar a permissão de Bluetooth do próprio app.
    static func printAll(path: String) -> Never {
        let jobs: [Data]
        do {
            jobs = try pages(url: URL(fileURLWithPath: path)).map { TSPL.job(for: $0.bitmap) }
        } catch {
            log("erro: \(error.localizedDescription)")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let printer = BLEPrinter()
        printer.onStatus = { log($0) }
        printer.onFinish = { result in
            switch result {
            case .success(let n): log("ok: \(n) etiqueta(s) enviada(s)"); exit(0)
            case .failure(let e): log("erro: \(e.localizedDescription)"); exit(1)
            }
        }
        log("enviando \(jobs.count) etiqueta(s)")
        printer.send(jobs: jobs)
        withExtendedLifetime(printer) { app.run() }
        exit(0)
    }
}

/// Decide, para a janela e para o --simular, entre o fluxo da Shopee e o genérico.
///  - imagem: sempre genérico;
///  - PDF: passa primeiro pelo fluxo da Shopee. Se ao menos uma página for
///    reconhecida como etiqueta ou DACE (PreparedPage.kind != nil, mesmo que a
///    conferência dessa página falhe), fica no fluxo da Shopee com todas as
///    páginas, como antes. Se nenhuma for (todas "Fora do padrão": sem QR e
///    Code 128, fora do layout A6/DACE, em branco ou ilegíveis), o arquivo vai
///    inteiro para o modo genérico.
/// Erros do arquivo todo (não abre, senha, sem páginas) continuam como erro.
enum FileRouter {
    enum Mode { case shopee, generic }

    static func prepare(url: URL) throws -> (mode: Mode, pages: [PreparedPage]) {
        if GenericPrint.isImage(url) { return (.generic, try GenericPrint.prepare(url: url)) }
        let shopee = try LabelPipeline.prepare(url: url)
        if isShopee(shopee) { return (.shopee, shopee) }
        return (.generic, try GenericPrint.prepare(url: url))
    }

    static func isShopee(_ pages: [PreparedPage]) -> Bool {
        pages.contains { $0.kind == .shippingLabel || $0.kind == .dace }
    }
}
