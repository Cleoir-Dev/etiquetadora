import Foundation
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

/// Medidas da etiqueta. 800 x 1200 pontos em 100 x 150 mm: 8 pontos por mm.
enum Label {
    static let widthDots = 800
    static let heightDots = 1200
    static let dotsPerMM: CGFloat = 8
    static let bytesPerRow = widthDots / 8
    /// Largura de uma A6 em pontos PDF: limite direito da etiqueta na folha A4.
    static let a6Width: CGFloat = 298
    static let a6Height: CGFloat = 421
}

enum Tuning {
    static let analysisDPI: CGFloat = 300
    static let inkThreshold: UInt8 = 245
    /// Cinza abaixo deste valor vira ponto preto. Acima de 128 para não perder
    /// fios de tabela com menos de 1 ponto que caem entre duas linhas de pixels.
    static let blackThreshold = 160
    /// Render em N vezes a resolução final e média por bloco antes do limiar.
    static let supersample = 4
}

enum PageKind {
    case shippingLabel
    case dace
    /// Modo genérico (GenericPrint): sem recorte nem conferência de códigos.
    case generic

    var title: String {
        switch self {
        case .shippingLabel: return "Etiqueta Shopee"
        case .dace: return "DACE"
        case .generic: return "Impressão genérica"
        }
    }
}

struct ScannedCode: Hashable {
    enum Symbology: String { case qr = "QR", code128 = "Code 128" }
    let symbology: Symbology
    let payload: String
    /// Em pontos PDF, origem no canto superior esquerdo. Fora do Hashable.
    var rect: CGRect = .zero

    static func == (a: ScannedCode, b: ScannedCode) -> Bool {
        a.symbology == b.symbology && a.payload == b.payload
    }
    func hash(into h: inout Hasher) {
        h.combine(symbology.rawValue)
        h.combine(payload)
    }
}

/// Imagem em tons de cinza, linha 0 no topo. 0 = preto, 255 = branco.
struct GrayImage {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    func makeCGImage() -> CGImage? {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Bitmap final de 1 bit no formato do comando BITMAP do TSPL: 100 bytes por
/// linha, bit mais significativo = ponto mais à esquerda, bit 0 = ponto preto.
/// Formato conferido na saída do driver do fabricante (rastertodlabel).
struct LabelBitmap {
    let rows: Data

    init(gray: GrayImage, threshold: Int) {
        precondition(gray.width == Label.widthDots && gray.height == Label.heightDots)
        var packed = [UInt8](repeating: 0xFF, count: Label.bytesPerRow * Label.heightDots)
        for y in 0..<gray.height {
            let row = y * gray.width
            for x in 0..<gray.width where Int(gray.pixels[row + x]) < threshold {
                packed[y * Label.bytesPerRow + x >> 3] &= ~(UInt8(0x80) >> UInt8(x & 7))
            }
        }
        rows = Data(packed)
    }

    /// Em DeviceGray de 1 bit, 0 é preto e 1 é branco: a mesma polaridade do TSPL.
    /// Os bytes da imagem são exatamente os que vão para a impressora.
    func makeCGImage() -> CGImage? {
        guard let provider = CGDataProvider(data: rows as CFData) else { return nil }
        return CGImage(width: Label.widthDots, height: Label.heightDots, bitsPerComponent: 1, bitsPerPixel: 1,
                       bytesPerRow: Label.bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func writePNG(to url: URL) throws {
        guard let image = makeCGImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw LabelError.renderFailed }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw LabelError.renderFailed }
    }

    /// Imagem ampliada sem suavização, para a leitura de conferência.
    func enlarged(by factor: Int) -> GrayImage {
        let w = Label.widthDots * factor, h = Label.heightDots * factor
        var px = [UInt8](repeating: 255, count: w * h)
        rows.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            for y in 0..<h {
                let sy = y / factor
                for x in 0..<w {
                    let sx = x / factor
                    let bit = src[sy * Label.bytesPerRow + sx >> 3] & (UInt8(0x80) >> UInt8(sx & 7))
                    if bit == 0 { px[y * w + x] = 0 }
                }
            }
        }
        return GrayImage(width: w, height: h, pixels: px)
    }
}

enum LabelError: LocalizedError {
    case unreadable
    case locked
    case empty
    case renderFailed

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Não consegui abrir este arquivo como PDF."
        case .locked: return "Este PDF está protegido por senha. Baixe ou gere de novo sem senha."
        case .empty: return "Este PDF não tem páginas."
        case .renderFailed: return "Não consegui gerar a imagem da etiqueta."
        }
    }
}

/// Resultado da análise e da conferência de uma página.
struct PreparedPage {
    let number: Int
    let kind: PageKind?
    /// Motivo pelo qual a página não pode ser impressa. nil = pronta.
    let problem: String?
    let sourceCodes: [ScannedCode]
    let bitmap: LabelBitmap?
    let details: String

    var isPrintable: Bool { kind != nil && problem == nil && bitmap != nil }
    var qrCount: Int { sourceCodes.filter { $0.symbology == .qr }.count }
    var barcodeCount: Int { sourceCodes.filter { $0.symbology == .code128 }.count }
}

enum LabelPipeline {
    /// Abre o PDF, classifica cada página, gera o bitmap e confere os códigos.
    static func prepare(url: URL) throws -> [PreparedPage] {
        guard let doc = PDFDocument(url: url) else { throw LabelError.unreadable }
        if doc.isLocked { throw LabelError.locked }
        guard doc.pageCount > 0 else { throw LabelError.empty }
        return (0..<doc.pageCount).map { i in
            guard let page = doc.page(at: i)?.pageRef else {
                return PreparedPage(number: i + 1, kind: nil, problem: "Não consegui ler esta página.",
                                    sourceCodes: [], bitmap: nil, details: "")
            }
            return autoreleasepool { prepare(page: page, number: i + 1) }
        }
    }

    private static func prepare(page: CGPDFPage, number: Int) -> PreparedPage {
        let geometry = PageGeometry(page)
        let scale = Tuning.analysisDPI / 72
        guard let scan = renderPage(geometry, scale: scale) else {
            return PreparedPage(number: number, kind: nil, problem: LabelError.renderFailed.errorDescription,
                                sourceCodes: [], bitmap: nil, details: "")
        }
        let codes = readCodes(in: scan).map { code -> ScannedCode in
            var c = code
            c.rect = CGRect(x: code.rect.minX / scale, y: code.rect.minY / scale,
                            width: code.rect.width / scale, height: code.rect.height / scale)
            return c
        }
        let ink = InkMap(scan, scale: scale)
        let plan = classify(geometry: geometry, ink: ink, codes: codes)
        guard let kind = plan.kind, let clip = plan.clip else {
            return PreparedPage(number: number, kind: nil, problem: plan.problem, sourceCodes: codes,
                                bitmap: nil, details: "")
        }
        // Barras em escala fracionária saem com larguras desiguais e deixam de ler.
        let barcodes = codes.filter { $0.symbology == .code128 }.map { Code128Bars.measure($0.rect, geometry: geometry, ink: ink) }
        guard barcodes.allSatisfy({ $0 != nil }) else {
            return PreparedPage(number: number, kind: kind, problem: "Não consegui medir as barras do Code 128 desta página. Não vou imprimir às cegas.",
                                sourceCodes: codes, bitmap: nil, details: "")
        }
        guard let rendered = renderLabel(geometry, kind: kind, clip: clip, qr: plan.qr, bars: barcodes.compactMap { $0 }, ink: ink) else {
            return PreparedPage(number: number, kind: kind, problem: LabelError.renderFailed.errorDescription,
                                sourceCodes: codes, bitmap: nil, details: "")
        }
        let bitmap = LabelBitmap(gray: rendered.gray, threshold: Tuning.blackThreshold)

        // Conferência: o que a impressora vai receber tem de ler igual ao PDF.
        let printed = readCodes(in: bitmap.enlarged(by: 3))
        let expected = Dictionary(codes.map { ($0, 1) }, uniquingKeysWith: +)
        let found = Dictionary(printed.map { ($0, 1) }, uniquingKeysWith: +)
        var problem: String?
        if expected != found {
            let missing = expected.reduce(0) { $0 + max(0, $1.value - (found[$1.key] ?? 0)) }
            problem = "Conferência falhou: \(missing) de \(codes.count) códigos não foram lidos na imagem final. Não vou imprimir esta página."
        }
        let details = String(format: "recorte %.0f x %.0f pt, %@", clip.width, clip.height, rendered.notes)
        return PreparedPage(number: number, kind: kind, problem: problem, sourceCodes: codes,
                            bitmap: bitmap, details: details)
    }

    // MARK: Classificação

    private struct Plan {
        var kind: PageKind?
        var clip: CGRect?
        var qr: CGRect?
        var problem: String?
    }

    private static func classify(geometry g: PageGeometry, ink: InkMap, codes: [ScannedCode]) -> Plan {
        guard let box = ink.bounds() else {
            return Plan(problem: "Esta página está em branco.")
        }
        let qrs = codes.filter { $0.symbology == .qr }
        let bars = codes.filter { $0.symbology == .code128 }
        let summary = "encontrei \(qrs.count) QR e \(bars.count) código(s) de barras"
        guard !qrs.isEmpty, !bars.isEmpty else {
            return Plan(problem: "Não parece uma etiqueta da Shopee: \(summary).")
        }

        // Etiqueta: área A6 no canto superior esquerdo, resto da folha vazio.
        let a6 = CGRect(x: 0, y: 0, width: Label.a6Width + 4, height: Label.a6Height + 4)
        let codesInA6 = codes.allSatisfy { a6.contains($0.rect) }
        if codesInA6, ink.outsideFraction(of: a6) <= 0.001 {
            guard let inA6 = ink.bounds(within: a6), inA6.width >= 200, inA6.height >= 300 else {
                return Plan(problem: "O conteúdo no canto da folha é pequeno demais para ser uma etiqueta (\(summary)).")
            }
            let clip = CGRect(x: 0, y: 0, width: min(inA6.maxX + 1, Label.a6Width), height: min(inA6.maxY + 1, g.height))
            return Plan(kind: .shippingLabel, clip: clip)
        }

        // DACE: largura da folha, a partir do topo, 1 QR e código de barras.
        let widePage = box.width >= g.width * 0.6 && box.minY <= g.height * 0.05 && box.height >= g.height * 0.3
        if widePage, qrs.count == 1, bars.count == 1 {
            let clip = box.insetBy(dx: -1, dy: -1).intersection(CGRect(x: 0, y: 0, width: g.width, height: g.height))
            let target = dacePrintArea()
            let ratio = (target.height / clip.height) / (target.width / clip.width)
            guard (1.0...2.5).contains(ratio) else {
                return Plan(problem: String(format: "O conteúdo teria de esticar %.1f vezes na vertical, fora do padrão do DACE.", ratio))
            }
            return Plan(kind: .dace, clip: clip, qr: ink.tightSquare(around: qrs[0].rect))
        }

        return Plan(problem: "A página não segue o padrão (etiqueta A6 no canto ou DACE no topo da folha): \(summary), conteúdo em \(Int(box.width)) x \(Int(box.height)) pt.")
    }

    private static func dacePrintArea() -> CGRect {
        let m = 1.5 * Label.dotsPerMM
        return CGRect(x: 0, y: 0, width: CGFloat(Label.widthDots), height: CGFloat(Label.heightDots)).insetBy(dx: m, dy: m)
    }

    // MARK: Render

    private static func renderLabel(_ g: PageGeometry, kind: PageKind, clip: CGRect, qr: CGRect?, bars: [Code128Bars], ink: InkMap) -> (gray: GrayImage, notes: String)? {
        let ss = Tuning.supersample
        let w = Label.widthDots * ss, h = Label.heightDots * ss
        guard let ctx = makeGrayContext(width: w, height: h) else { return nil }
        ctx.scaleBy(x: CGFloat(ss), y: CGFloat(ss))
        var notes: String
        let area: CGRect, sx: CGFloat, sy: CGFloat, target: CGRect

        switch kind {
        case .shippingLabel:
            area = CGRect(x: 0, y: 0, width: CGFloat(Label.widthDots), height: CGFloat(Label.heightDots))
                .insetBy(dx: 2 * Label.dotsPerMM, dy: 2 * Label.dotsPerMM)
            let s = min(area.width / clip.width, area.height / clip.height)
            let size = CGSize(width: clip.width * s, height: clip.height * s)
            target = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                            width: size.width, height: size.height)
            sx = s
            sy = s
            g.draw(in: ctx, clip: clip, target: target)
            notes = String(format: "proporcional, %.1f x %.1f mm", size.width / Label.dotsPerMM, size.height / Label.dotsPerMM)

        case .dace:
            area = dacePrintArea()
            target = area
            g.draw(in: ctx, clip: clip, target: area)
            sx = area.width / clip.width
            sy = area.height / clip.height
            var qrNote = "QR não refeito"
            if let qr {
                // O esticamento deforma o QR: cobre e redesenha quadrado, no mesmo centro.
                let stretched = CGRect(x: target.minX + (qr.minX - clip.minX) * sx, y: target.minY + (qr.minY - clip.minY) * sy,
                                       width: qr.width * sx, height: qr.height * sy)
                let side = qr.width * sy
                var square = CGRect(x: stretched.midX - side / 2, y: stretched.midY - side / 2, width: side, height: side)
                square.origin.x = min(max(square.minX, area.minX), area.maxX - side)
                square.origin.y = min(max(square.minY, area.minY), area.maxY - side)
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(flipped(stretched.union(square)))
                g.draw(in: ctx, clip: qr, target: square)
                qrNote = String(format: "QR quadrado de %.1f mm", side / Label.dotsPerMM)
            }
            notes = String(format: "escala x %.3f, y %.3f, %@", sx / 2.8222, sy / 2.8222, qrNote)

        case .generic:
            // classify() nunca devolve .generic: o modo genérico tem render próprio.
            return nil
        }

        for bar in bars {
            let mapped = CGRect(x: target.minX + (bar.rect.minX - clip.minX) * sx, y: target.minY + (bar.rect.minY - clip.minY) * sy,
                                width: bar.rect.width * sx, height: bar.rect.height * sy)
            // Maior múltiplo inteiro que não invade conteúdo vizinho.
            var dots = max(2, Int((mapped.width / CGFloat(bar.moduleCount)).rounded()))
            func placed(_ k: Int) -> CGRect {
                let w = CGFloat(bar.moduleCount * k)
                let x = min(max((mapped.midX - w / 2).rounded(), area.minX), area.maxX - w)
                return CGRect(x: x, y: mapped.minY.rounded(.down), width: w, height: mapped.height.rounded(.up))
            }
            func collides(_ r: CGRect) -> Bool {
                // Faixa do lado de fora do símbolo original, convertida para a página, com 3 módulos de folga.
                let gap = 3 * CGFloat(dots)
                let left = (r.minX - gap - target.minX) / sx + clip.minX, right = (r.maxX + gap - target.minX) / sx + clip.minX
                let y = bar.rect.minY, h = bar.rect.height
                return ink.hasInk(CGRect(x: left, y: y, width: max(0, bar.rect.minX - 1 - left), height: h))
                    || ink.hasInk(CGRect(x: bar.rect.maxX + 1, y: y, width: max(0, right - bar.rect.maxX - 1), height: h))
            }
            while dots > 2, placed(dots).width > area.width || collides(placed(dots)) { dots -= 1 }
            let final = placed(dots)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(flipped(mapped.union(final).insetBy(dx: -1, dy: 0)))
            ctx.setFillColor(gray: 0, alpha: 1)
            var x = final.minX
            for (i, modules) in bar.runs.enumerated() {
                let w = CGFloat(modules * dots)
                if i % 2 == 0 { ctx.fill(flipped(CGRect(x: x, y: final.minY, width: w, height: final.height))) }
                x += w
            }
            notes += String(format: ", Code 128 com %d pontos por módulo", dots)
        }

        guard let data = ctx.data else { return nil }
        let stride = ctx.bytesPerRow
        let src = data.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 255, count: Label.widthDots * Label.heightDots)
        for y in 0..<Label.heightDots {
            for x in 0..<Label.widthDots {
                var sum = 0
                for dy in 0..<ss {
                    let row = src + (y * ss + dy) * stride + x * ss
                    for dx in 0..<ss { sum += Int(row[dx]) }
                }
                out[y * Label.widthDots + x] = UInt8(sum / (ss * ss))
            }
        }
        return (GrayImage(width: Label.widthDots, height: Label.heightDots, pixels: out), notes)
    }

    /// Converte um retângulo com origem no topo para a origem embaixo do CG.
    private static func flipped(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: CGFloat(Label.heightDots) - r.maxY, width: r.width, height: r.height)
    }

    fileprivate static func makeGrayContext(width: Int, height: Int) -> CGContext? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .none
        return ctx
    }

    private static func renderPage(_ g: PageGeometry, scale: CGFloat) -> GrayImage? {
        let w = Int((g.width * scale).rounded(.up)), h = Int((g.height * scale).rounded(.up))
        guard let ctx = makeGrayContext(width: w, height: h) else { return nil }
        ctx.scaleBy(x: CGFloat(w) / g.width, y: CGFloat(h) / g.height)
        g.drawWhole(in: ctx)
        guard let data = ctx.data else { return nil }
        var px = [UInt8](repeating: 255, count: w * h)
        let stride = ctx.bytesPerRow
        let src = data.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            px.withUnsafeMutableBufferPointer { dst in
                (dst.baseAddress! + y * w).update(from: src + y * stride, count: w)
            }
        }
        return GrayImage(width: w, height: h, pixels: px)
    }

    // MARK: Leitura de códigos

    /// Lê QR e Code 128. rect vem em pixels da imagem, origem no topo.
    static func readCodes(in image: GrayImage) -> [ScannedCode] {
        guard let cg = image.makeCGImage() else { return [] }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .code128]
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        } catch {
            return []
        }
        var result: [ScannedCode] = []
        let w = CGFloat(image.width), h = CGFloat(image.height)
        for obs in request.results ?? [] {
            guard let payload = obs.payloadStringValue else { continue }
            let sym: ScannedCode.Symbology = obs.symbology == .qr ? .qr : .code128
            let b = obs.boundingBox
            let rect = CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            // Vision pode devolver o mesmo símbolo duas vezes.
            let repeated = result.contains { $0.payload == payload && $0.symbology == sym && $0.rect.contains(center) }
            if !repeated { result.append(ScannedCode(symbology: sym, payload: payload, rect: rect)) }
        }
        return result
    }
}

/// Página PDF com a rotação e o crop já aplicados, medida em pontos.
struct PageGeometry {
    let page: CGPDFPage
    let width: CGFloat
    let height: CGFloat

    init(_ page: CGPDFPage) {
        self.page = page
        let box = page.getBoxRect(.cropBox)
        let turned = abs(page.rotationAngle) % 180 == 90
        width = turned ? box.height : box.width
        height = turned ? box.width : box.height
    }

    func drawWhole(in ctx: CGContext) {
        ctx.saveGState()
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: width, height: height),
                                                 rotate: 0, preserveAspectRatio: false))
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }

    /// Desenha `clip` (pontos, origem no topo da página) em `target` (pontos da
    /// etiqueta, origem no topo), esticando se as proporções forem diferentes.
    func draw(in ctx: CGContext, clip: CGRect, target: CGRect) {
        let dest = CGRect(x: target.minX, y: CGFloat(Label.heightDots) - target.maxY, width: target.width, height: target.height)
        ctx.saveGState()
        ctx.clip(to: dest)
        ctx.translateBy(x: dest.minX, y: dest.minY)
        ctx.scaleBy(x: target.width / clip.width, y: target.height / clip.height)
        ctx.translateBy(x: -clip.minX, y: -(height - clip.maxY))
        drawWhole(in: ctx)
        ctx.restoreGState()
    }
}

/// Varredura de pixels da página para localizar o conteúdo.
struct InkMap {
    private let image: GrayImage
    private let scale: CGFloat

    init(_ image: GrayImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
    }

    private func isInk(_ x: Int, _ y: Int) -> Bool {
        image.pixels[y * image.width + x] < Tuning.inkThreshold
    }

    private func pixelRange(_ r: CGRect) -> (x: Range<Int>, y: Range<Int>) {
        let x0 = max(0, Int(r.minX * scale)), x1 = min(image.width, Int((r.maxX * scale).rounded(.up)))
        let y0 = max(0, Int(r.minY * scale)), y1 = min(image.height, Int((r.maxY * scale).rounded(.up)))
        return (x0..<max(x0, x1), y0..<max(y0, y1))
    }

    func bounds(within region: CGRect? = nil) -> CGRect? {
        let full = CGRect(x: 0, y: 0, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let (xs, ys) = pixelRange(region ?? full)
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in ys {
            for x in xs where isInk(x, y) {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
                      width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
    }

    func hasInk(_ region: CGRect) -> Bool {
        guard region.width > 0, region.height > 0 else { return false }
        let (xs, ys) = pixelRange(region)
        return ys.contains { y in xs.contains { isInk($0, y) } }
    }

    /// Faixa vertical (pontos) de um código de barras: linhas contínuas, a
    /// partir de `y`, em que as colunas de `xRange` têm barras.
    func barRows(xRange: ClosedRange<CGFloat>, around y: CGFloat, limit: CGFloat) -> ClosedRange<CGFloat> {
        let (xs, ys) = pixelRange(CGRect(x: xRange.lowerBound, y: y - limit, width: xRange.upperBound - xRange.lowerBound, height: 2 * limit))
        let rows = run(in: ys, center: Int(y * scale), gap: 2) { row in
            xs.reduce(0) { $0 + (isInk($1, row) ? 1 : 0) } * 4 >= xs.count
        }
        return CGFloat(rows.lowerBound) / scale...CGFloat(rows.upperBound) / scale
    }

    /// Fração dos pixels fora de `region` que têm conteúdo.
    func outsideFraction(of region: CGRect) -> Double {
        let (xs, ys) = pixelRange(region)
        var ink = 0
        for y in 0..<image.height {
            for x in 0..<image.width where isInk(x, y) && !(xs.contains(x) && ys.contains(y)) { ink += 1 }
        }
        let outside = image.width * image.height - xs.count * ys.count
        return outside > 0 ? Double(ink) / Double(outside) : 0
    }

    /// Ajusta a caixa aproximada do leitor às bordas reais do QR. Num QR toda
    /// linha e coluna do símbolo têm preto, então a projeção é contínua até a
    /// zona de silêncio. Se o resultado não for coerente, fica a caixa do leitor.
    func tightSquare(around box: CGRect) -> CGRect {
        let wide = box.insetBy(dx: -box.width * 0.1, dy: -box.height * 0.1)
        let (wx, wy) = pixelRange(wide)
        let (bx, by) = pixelRange(box)
        let cols = run(in: wx, center: (bx.lowerBound + bx.upperBound) / 2) { x in by.contains { isInk(x, $0) } }
        let rows = run(in: wy, center: (by.lowerBound + by.upperBound) / 2) { y in bx.contains { isInk($0, y) } }
        let tight = CGRect(x: CGFloat(cols.lowerBound) / scale, y: CGFloat(rows.lowerBound) / scale,
                           width: CGFloat(cols.count) / scale, height: CGFloat(rows.count) / scale)
        let square = abs(tight.width - tight.height) <= tight.width * 0.04
        let similar = abs(tight.width - box.width) <= box.width * 0.1
        let base = square && similar ? tight : box
        let side = max(base.width, base.height) * 1.04
        return CGRect(x: base.midX - side / 2, y: base.midY - side / 2, width: side, height: side)
    }

    private func run(in range: Range<Int>, center: Int, gap: Int = 4, hasInk: (Int) -> Bool) -> Range<Int> {
        func walk(from start: Int, step: Int) -> Int {
            var last = start, blank = 0, i = start
            while range.contains(i), blank < gap {
                if hasInk(i) { last = i; blank = 0 } else { blank += 1 }
                i += step
            }
            return last
        }
        let lo = walk(from: center, step: -1), hi = walk(from: center, step: 1)
        return lo..<(hi + 1)
    }
}

/// Barras de um Code 128 medidas no PDF, em módulos.
struct Code128Bars: Equatable {
    /// Larguras em módulos, alternando barra e espaço, começando por barra.
    let runs: [Int]
    /// Área do símbolo em pontos PDF.
    let rect: CGRect

    var moduleCount: Int { runs.reduce(0, +) }

    /// Mede o símbolo numa faixa horizontal em 16x e valida a estrutura: cada
    /// símbolo tem 6 elementos somando 11 módulos e o stop tem 7 somando 13.
    static func measure(_ box: CGRect, geometry g: PageGeometry, ink: InkMap) -> Code128Bars? {
        guard box.width > box.height * 0.5 else { return nil }
        let scale: CGFloat = 16, bandHeight: CGFloat = 3
        let band = CGRect(x: max(0, box.minX - box.width * 0.15), y: box.midY - bandHeight / 2,
                          width: box.width * 1.3, height: bandHeight)
        let w = Int(band.width * scale), h = Int(bandHeight * scale)
        guard let ctx = LabelPipeline.makeGrayContext(width: w, height: h) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -band.minX, y: -(g.height - band.maxY))
        g.drawWhole(in: ctx)
        guard let data = ctx.data else { return nil }
        let px = data.assumingMemoryBound(to: UInt8.self), rowBytes = ctx.bytesPerRow

        // Colunas pretas e brancas, pela média da faixa.
        var segments: [(black: Bool, start: Int, length: Int)] = []
        for x in 0..<w {
            var sum = 0
            for y in 0..<h { sum += Int(px[y * rowBytes + x]) }
            let black = sum / h < 128
            if segments.last?.black == black {
                segments[segments.count - 1].length += 1
            } else {
                segments.append((black, x, 1))
            }
        }
        // O símbolo é a sequência em volta do centro; a zona de silêncio o encerra.
        // A mediana das barras vale 1 ou 2 módulos e não sofre com fios de moldura.
        let blacks = segments.filter(\.black).map(\.length).sorted()
        guard !blacks.isEmpty else { return nil }
        let maxGap = blacks[blacks.count / 2] * 5
        var groups: [[(black: Bool, start: Int, length: Int)]] = [[]]
        for s in segments {
            if !s.black, s.length > maxGap {
                groups.append([])
            } else if s.black || !groups[groups.count - 1].isEmpty {
                groups[groups.count - 1].append(s)
            }
        }
        let center = Int((box.midX - band.minX) * scale)
        guard var symbol = groups.first(where: { g in
            guard let a = g.first, let b = g.last else { return false }
            return a.start <= center && center < b.start + b.length
        }) else { return nil }
        if symbol.last?.black == false { symbol.removeLast() }

        guard symbol.count >= 13, (symbol.count - 7) % 6 == 0 else { return nil }
        let total = (symbol.count - 7) / 6 * 11 + 13
        let span = symbol.reduce(0) { $0 + $1.length }
        let module = Double(span) / Double(total)
        let runs = symbol.map { Int((Double($0.length) / module).rounded()) }
        guard runs.allSatisfy({ (1...4).contains($0) }) else { return nil }
        for i in stride(from: 0, to: runs.count - 7, by: 6) where runs[i..<(i + 6)].reduce(0, +) != 11 { return nil }
        guard runs.suffix(7).reduce(0, +) == 13 else { return nil }

        let left = band.minX + CGFloat(symbol[0].start) / scale
        let right = left + CGFloat(span) / scale
        let rows = ink.barRows(xRange: left...right, around: box.midY, limit: max(box.height, 60))
        return Code128Bars(runs: runs, rect: CGRect(x: left, y: rows.lowerBound, width: right - left,
                                                    height: rows.upperBound - rows.lowerBound))
    }
}
