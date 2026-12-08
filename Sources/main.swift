import AppKit
import CoreBluetooth

// Uso normal: arrastar um PDF (ou uma imagem) sobre o ícone do app.
// Linha de comando (diagnóstico):
//   Etiquetadora   --simular arquivo.pdf pasta   gera PNG e TSPL, sem Bluetooth (fluxo Shopee)
//   Etiquetadora   --simular-janela arquivo pasta
//                                                idem, com a escolha Shopee/genérico da janela
//   Etiquetadora   --generico-simular arquivo pasta
//                                                idem, modo genérico (PDF ou imagem)
//   Etiquetadora   --permissao                   mostra o estado da permissão
//   open -a "Etiquetadora" arquivo.pdf --args --auto-pagina N
//                                                marca só a página N e imprime

func argument(after flag: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// --simular: sempre o fluxo da Shopee (como sempre foi). --simular-janela:
/// mesma decisão da janela (FileRouter), Shopee ou genérico.
func simulate(pdf: String, folder: String, routed: Bool = false) -> Int32 {
    let out = URL(fileURLWithPath: folder, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        let url = URL(fileURLWithPath: pdf)
        let pages: [PreparedPage]
        if routed {
            let r = try FileRouter.prepare(url: url)
            log("modo: \(r.mode == .shopee ? "Shopee" : "genérico")")
            pages = r.pages
        } else {
            pages = try LabelPipeline.prepare(url: url)
        }
        for page in pages {
            let kind = page.kind?.title ?? "fora do padrão"
            log("página \(page.number): \(kind); \(page.qrCount) QR + \(page.barcodeCount) Code 128 no PDF; \(page.details)")
            if let problem = page.problem { log("  problema: \(problem)"); failed = true } else { log(page.kind == .generic ? "  sem conferência (genérico)" : "  conferência ok") }
            if let bitmap = page.bitmap {
                try bitmap.writePNG(to: out.appendingPathComponent("p\(page.number).png"))
                try TSPL.job(for: bitmap).write(to: out.appendingPathComponent("p\(page.number).tspl"))
            }
        }
        return failed ? 1 : 0
    } catch {
        log("erro: \(error.localizedDescription)")
        return 2
    }
}

if CommandLine.arguments.contains("--simular") {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--simular"), i + 2 < args.count else {
        log("uso: --simular arquivo.pdf pasta")
        exit(64)
    }
    // Imagem vai sempre para o modo genérico, como na janela do app.
    if GenericPrint.isImage(URL(fileURLWithPath: args[i + 1])) {
        exit(GenericPrint.simulate(path: args[i + 1], folder: args[i + 2]))
    }
    exit(simulate(pdf: args[i + 1], folder: args[i + 2]))
}

if CommandLine.arguments.contains("--simular-janela") {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--simular-janela"), i + 2 < args.count else {
        log("uso: --simular-janela arquivo pasta")
        exit(64)
    }
    exit(simulate(pdf: args[i + 1], folder: args[i + 2], routed: true))
}

if let path = argument(after: "--generico-simular"), let folder = argument(after: path) {
    exit(GenericPrint.simulate(path: path, folder: folder))
}

if let path = argument(after: "--generico") {
    GenericPrint.printAll(path: path)
}

if CommandLine.arguments.contains("--permissao") {
    let names: [CBManagerAuthorization: String] = [.notDetermined: "ainda não perguntada", .restricted: "restrita",
                                                   .denied: "negada", .allowedAlways: "permitida"]
    log("Bluetooth: \(names[CBManager.authorization] ?? "desconhecida")")
    exit(0)
}

let delegate = AppDelegate()
delegate.autoPage = argument(after: "--auto-pagina").flatMap(Int.init)
let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
