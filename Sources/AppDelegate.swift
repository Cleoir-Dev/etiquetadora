import AppKit
import CoreBluetooth
import UniformTypeIdentifiers

/// Área da janela que aceita soltar um PDF ou uma imagem.
final class DropView: NSView {
    var onDrop: (URL) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("não usado") }

    private func file(in info: NSDraggingInfo) -> URL? {
        let types = [UTType.pdf.identifier, UTType.image.identifier]
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingContentsConformToTypes: types]
        return (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?.first
    }
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { file(in: info) == nil ? [] : .copy }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        guard let url = file(in: info) else { return false }
        onDrop(url)
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// Com `--auto-pagina N`, ao abrir um PDF marca só a página N e imprime.
    var autoPage: Int?

    private var window: NSWindow!
    private let dropView = DropView(frame: NSRect(x: 0, y: 0, width: 620, height: 580))
    private var stack = NSStackView()
    private var pages: [PreparedPage] = []
    private var checkboxes: [Int: NSButton] = [:]
    private var printer: BLEPrinter?
    private var busy = false
    private var stopRequested = false
    private var progress: NSProgressIndicator?
    private var statusLabel: NSTextField?
    private var cancelButton: NSButton?
    private var pendingURL: URL?
    private var openedAnyFile = false

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        window = NSWindow(contentRect: dropView.frame, styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Etiquetadora"
        window.contentView = dropView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        dropView.onDrop = { [weak self] in self?.open($0) }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: dropView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: dropView.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: dropView.topAnchor, constant: 20),
        ])
        if let pendingURL { open(pendingURL) } else if !openedAnyFile { showWelcome() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let menu = NSMenu()
        menu.addItem(withTitle: "Sair do Etiquetadora", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = menu
        NSApp.mainMenu = main
    }

    // MARK: Abertura de arquivos

    func application(_ app: NSApplication, open urls: [URL]) {
        let supported = urls.first { $0.pathExtension.lowercased() == "pdf" || GenericPrint.isImage($0) }
        guard let url = supported ?? urls.first else { return }
        openedAnyFile = true
        if window == nil { pendingURL = url } else { open(url) }
    }

    private func open(_ url: URL) {
        guard !busy else {
            statusLabel?.stringValue = "Aguarde terminar o envio atual antes de abrir outro arquivo."
            return
        }
        // Imagem vai sempre para o modo genérico; PDF fica no fluxo da Shopee se
        // alguma página for etiqueta ou DACE, senão vai para o genérico (FileRouter).
        let image = GenericPrint.isImage(url)
        busy = true
        reset()
        stack.addArrangedSubview(text(image ? "Preparando a imagem…" : "Analisando o arquivo…"))
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.startAnimation(nil)
        stack.addArrangedSubview(spinner)

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FileRouter.prepare(url: url).pages }
            DispatchQueue.main.async { [self] in
                busy = false
                switch result {
                case .success(let prepared): show(prepared)
                case .failure(let error): showError(error.localizedDescription)
                }
            }
        }
    }

    @objc private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .image]
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.open(url) }
        }
    }

    // MARK: Telas

    private func reset() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        checkboxes = [:]
        progress = nil
        statusLabel = nil
        cancelButton = nil
    }

    private func text(_ value: String, bold: Bool = false, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: value)
        label.font = bold ? .boldSystemFont(ofSize: 14) : .systemFont(ofSize: 13)
        label.textColor = color
        label.preferredMaxLayoutWidth = 580
        return label
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 10
        return r
    }

    private func button(_ title: String, _ action: Selector, primary: Bool = false) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        if primary { b.keyEquivalent = "\r" }
        return b
    }

    private func showWelcome() {
        reset()
        stack.addArrangedSubview(text("Arraste um PDF ou uma imagem sobre o ícone do app ou sobre esta janela.", bold: true))
        let hint = text("Etiqueta da Shopee é recortada e conferida; outros arquivos saem em tamanho real, no topo (ou reduzidos se passarem de 100×150 mm).",
                        color: .secondaryLabelColor)
        hint.font = .systemFont(ofSize: 11)
        stack.addArrangedSubview(hint)
        stack.addArrangedSubview(button("Escolher arquivo…", #selector(chooseFile)))
    }

    private func showError(_ message: String) {
        reset()
        stack.addArrangedSubview(text(message, bold: true, color: .systemRed))
        stack.addArrangedSubview(text("Nada foi enviado para a impressora."))
        stack.addArrangedSubview(button("Escolher outro arquivo…", #selector(chooseFile)))
        log("erro: \(message)")
    }

    private func show(_ prepared: [PreparedPage]) {
        pages = prepared
        reset()
        let printable = prepared.filter(\.isPrintable)
        stack.addArrangedSubview(text(printable.isEmpty ? "Nenhuma página pode ser impressa." : "Quais páginas imprimir?", bold: true,
                                      color: printable.isEmpty ? .systemRed : .labelColor))
        if prepared.contains(where: { $0.kind == .generic }) {
            let note = text("Não é etiqueta da Shopee: impressão genérica, sem recorte nem conferência de códigos.",
                            color: .secondaryLabelColor)
            note.font = .systemFont(ofSize: 11)
            stack.addArrangedSubview(note)
        }

        let pageRow = NSStackView()
        pageRow.orientation = .horizontal
        pageRow.alignment = .top
        pageRow.spacing = 16
        for page in prepared { pageRow.addArrangedSubview(card(for: page)) }
        let scroll = NSScrollView()
        scroll.documentView = pageRow
        scroll.hasHorizontalScroller = prepared.count > 2
        scroll.drawsBackground = false
        pageRow.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: 580),
            scroll.heightAnchor.constraint(equalToConstant: 440),
            pageRow.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            pageRow.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        stack.addArrangedSubview(scroll)

        var buttons: [NSView] = []
        if !printable.isEmpty { buttons.append(button("Imprimir", #selector(printSelected), primary: true)) }
        buttons.append(button("Escolher outro arquivo…", #selector(chooseFile)))
        stack.addArrangedSubview(row(buttons))

        if let autoPage {
            self.autoPage = nil
            checkboxes.forEach { $1.state = $0 == autoPage ? .on : .off }
            if prepared.first(where: { $0.number == autoPage })?.isPrintable == true {
                printSelected()
            } else {
                log("auto: página \(autoPage) não está pronta; nada enviado")
                NSApp.terminate(nil)
            }
        }
    }

    private func card(for page: PreparedPage) -> NSView {
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 6
        v.widthAnchor.constraint(equalToConstant: 270).isActive = true

        let name = page.kind?.title ?? "Fora do padrão"
        if page.isPrintable {
            let check = NSButton(checkboxWithTitle: "Página \(page.number): \(name)", target: nil, action: nil)
            check.state = .on
            checkboxes[page.number] = check
            v.addArrangedSubview(check)
            let summary = page.kind == .generic
                ? "Sem conferência de códigos: \(page.details)"
                : "\(page.sourceCodes.count) códigos conferidos (\(page.qrCount) QR, \(page.barcodeCount) Code 128)"
            let ok = text(summary, color: .secondaryLabelColor)
            ok.font = .systemFont(ofSize: 11)
            ok.preferredMaxLayoutWidth = 260
            v.addArrangedSubview(ok)
        } else {
            v.addArrangedSubview(text("Página \(page.number): \(name)", bold: true, color: .systemRed))
            let why = text(page.problem ?? "", color: .systemRed)
            why.preferredMaxLayoutWidth = 260
            v.addArrangedSubview(why)
        }
        if let image = page.bitmap?.makeCGImage() {
            let view = NSImageView(image: NSImage(cgImage: image, size: NSSize(width: 240, height: 360)))
            view.imageScaling = .scaleProportionallyUpOrDown
            view.wantsLayer = true
            view.layer?.borderColor = NSColor.separatorColor.cgColor
            view.layer?.borderWidth = 1
            view.widthAnchor.constraint(equalToConstant: 240).isActive = true
            view.heightAnchor.constraint(equalToConstant: 360).isActive = true
            v.addArrangedSubview(view)
        }
        return v
    }

    // MARK: Impressão

    @objc private func printSelected() {
        let selected = pages.filter { $0.isPrintable && checkboxes[$0.number]?.state == .on }
        guard !selected.isEmpty else {
            NSSound.beep()
            return
        }
        let jobs = selected.compactMap { $0.bitmap }.map(TSPL.job(for:))
        busy = true
        stopRequested = false
        reset()

        let names = selected.map { "página \($0.number)" }.joined(separator: " e ")
        stack.addArrangedSubview(text("Imprimindo \(names)", bold: true))
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.widthAnchor.constraint(equalToConstant: 580).isActive = true
        stack.addArrangedSubview(bar)
        let status = text("Começando…")
        stack.addArrangedSubview(status)
        progress = bar
        statusLabel = status
        if jobs.count > 1 {
            let cancel = button("Parar depois desta etiqueta", #selector(requestStop))
            cancelButton = cancel
            stack.addArrangedSubview(cancel)
        }

        let started = Date()
        var lastLogged = -1
        let p = BLEPrinter()
        printer = p
        p.shouldStopAfterCurrent = { [weak self] in self?.stopRequested ?? true }
        p.onStatus = { [weak self] message in
            self?.statusLabel?.stringValue = message
            log(message)
        }
        p.onProgress = { [weak self] _, fraction in
            self?.progress?.doubleValue = fraction
            let percent = Int(fraction * 100)
            if percent / 10 != lastLogged {
                lastLogged = percent / 10
                log(String(format: "progresso %d%% em %.1f s", percent, Date().timeIntervalSince(started)))
            }
        }
        p.onFinish = { [weak self] result in
            self?.finished(result, total: jobs.count, seconds: Date().timeIntervalSince(started))
        }
        log("enviando \(jobs.count) trabalho(s), \(jobs.reduce(0) { $0 + $1.count }) bytes, autorização BT \(CBManager.authorization.rawValue)")
        p.send(jobs: jobs)
    }

    @objc private func requestStop() {
        stopRequested = true
        cancelButton?.isEnabled = false
        cancelButton?.title = "Vai parar ao fim desta etiqueta"
    }

    private func finished(_ result: Result<Int, PrinterError>, total: Int, seconds: TimeInterval) {
        busy = false
        printer = nil
        cancelButton?.removeFromSuperview()
        switch result {
        case .success(let sent):
            progress?.doubleValue = 1
            let summary = sent == total
                ? "Envio concluído em \(Int(seconds.rounded())) s. Confira a etiqueta na impressora."
                : "Parado a pedido: \(sent) de \(total) etiquetas enviadas."
            statusLabel?.stringValue = summary
            statusLabel?.textColor = .systemGreen
            log(String(format: "concluído: %d de %d em %.1f s", sent, total, seconds))
        case .failure(let error):
            let message = error.localizedDescription
            statusLabel?.stringValue = message
            statusLabel?.textColor = .systemRed
            log(String(format: "falhou em %.1f s: %@", seconds, message))
        }
        stack.addArrangedSubview(button("Escolher outro arquivo…", #selector(chooseFile)))
        if pages.contains(where: \.isPrintable), case .failure = result {
            stack.addArrangedSubview(button("Voltar às páginas", #selector(backToPages)))
        }
    }

    @objc private func backToPages() { show(pages) }

    // MARK: Encerramento

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard printer != nil else { return .terminateNow }
        statusLabel?.stringValue = "Aguarde o fim do envio: interromper deixa a impressora travada no meio da etiqueta."
        return .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        applicationShouldTerminate(NSApp) == .terminateNow
    }
}

/// Registro para diagnóstico. Nunca inclui nome de arquivo nem conteúdo dos códigos.
func log(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}
