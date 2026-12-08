import Foundation
import CoreBluetooth

enum PrinterError: LocalizedError {
    case bluetoothOff
    case unauthorized
    case unsupported
    case permissionPending
    case notFound
    case connectFailed(String)
    case serviceMissing
    case disconnected(sent: Int, total: Int)
    case writeFailed(String)
    case writeTimeout

    var errorDescription: String? {
        switch self {
        case .bluetoothOff:
            return "O Bluetooth do Mac está desligado. Ligue em Ajustes do Sistema > Bluetooth e tente de novo."
        case .unauthorized:
            return "O app não tem permissão de Bluetooth. Abra Ajustes do Sistema > Privacidade e Segurança > Bluetooth, ative \"Etiquetadora\" e tente de novo."
        case .unsupported:
            return "Este Mac não oferece Bluetooth LE."
        case .permissionPending:
            return "O macOS está esperando a permissão de Bluetooth. Clique em Permitir no aviso e tente de novo."
        case .notFound:
            return "Impressora não encontrada. Confira se ela está ligada, perto do Mac e sem outro aparelho conectado a ela."
        case .connectFailed(let why):
            return "A impressora apareceu, mas a conexão falhou (\(why)). Desligue e ligue a impressora e tente de novo."
        case .serviceMissing:
            return "Conectei, mas a impressora não ofereceu o canal de impressão esperado."
        case .disconnected(let sent, let total):
            return "A conexão caiu durante o envio (\(sent) de \(total) bytes). Desligue e ligue a impressora antes de tentar de novo, para ela descartar o trabalho incompleto."
        case .writeFailed(let why):
            return "A impressora recusou os dados (\(why)). Desligue e ligue a impressora antes de tentar de novo."
        case .writeTimeout:
            return "A impressora parou de responder durante o envio. Desligue e ligue a impressora antes de tentar de novo."
        }
    }
}

/// Envia trabalhos TSPL pela característica de escrita BLE da Oasis.
/// Controle de fluxo: um bloco por vez, com escrita com resposta; o próximo só
/// sai depois do didWriteValueFor do anterior.
final class BLEPrinter: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let namePrefix = "OIA-8370"
    static let service = CBUUID(string: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2")
    static let characteristic = CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F")
    /// Tamanho de bloco validado no teste de texto.
    static let chunkSize = 100
    static let scanTimeout: TimeInterval = 20
    static let connectTimeout: TimeInterval = 20
    static let writeTimeout: TimeInterval = 15
    static let permissionTimeout: TimeInterval = 120
    /// Tempo para a impressora terminar uma etiqueta antes de receber a próxima.
    static let pauseBetweenLabels: TimeInterval = 8
    /// Espera antes de desconectar, para o último bloco ser processado.
    static let settleTime: TimeInterval = 3

    var onStatus: (String) -> Void = { _ in }
    /// (trabalho atual a partir de 0, fração total de 0 a 1)
    var onProgress: (Int, Double) -> Void = { _, _ in }
    var onFinish: (Result<Int, PrinterError>) -> Void = { _ in }
    /// Consultado entre etiquetas, nunca no meio de uma: um BITMAP interrompido
    /// deixa a impressora esperando bytes e estraga o trabalho seguinte.
    var shouldStopAfterCurrent: () -> Bool = { false }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeTarget: CBCharacteristic?
    private var jobs: [Data] = []
    private var jobIndex = 0
    private var offset = 0
    private var sentTotal = 0
    private var acknowledged = 0
    private var inFlight = 0
    private var totalBytes = 0
    private var finished = false
    private var watchdog: DispatchWorkItem?

    func send(jobs: [Data]) {
        self.jobs = jobs
        totalBytes = jobs.reduce(0) { $0 + $1.count }
        onStatus("Ligando o Bluetooth…")
        central = CBCentralManager(delegate: self, queue: .main)
        if CBManager.authorization == .notDetermined {
            onStatus("Se o macOS perguntar, clique em Permitir para usar o Bluetooth.")
            arm(Self.permissionTimeout, .permissionPending)
        }
    }

    private func arm(_ seconds: TimeInterval, _ error: PrinterError) {
        watchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.finish(.failure(error)) }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func finish(_ result: Result<Int, PrinterError>) {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        onFinish(result)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            guard peripheral == nil else { return }
            onStatus("Procurando a impressora…")
            arm(Self.scanTimeout, .notFound)
            c.scanForPeripherals(withServices: nil, options: nil)
        case .poweredOff: finish(.failure(.bluetoothOff))
        case .unauthorized: finish(.failure(.unauthorized))
        case .unsupported: finish(.failure(.unsupported))
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = p.name ?? (ad[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        guard peripheral == nil, name.hasPrefix(Self.namePrefix) else { return }
        peripheral = p
        c.stopScan()
        p.delegate = self
        onStatus("Conectando em \(name)…")
        arm(Self.connectTimeout, .connectFailed("tempo esgotado"))
        c.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        onStatus("Conectada. Preparando o envio…")
        p.discoverServices([Self.service])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        finish(.failure(.connectFailed(error?.localizedDescription ?? "erro desconhecido")))
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        // Com todos os bytes confirmados o trabalho já está na impressora.
        if sentTotal == totalBytes, acknowledged == totalBytes { return finish(.success(jobs.count)) }
        finish(.failure(.disconnected(sent: acknowledged, total: totalBytes)))
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let s = p.services?.first(where: { $0.uuid == Self.service }) else {
            return finish(.failure(.serviceMissing))
        }
        p.discoverCharacteristics([Self.characteristic], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard error == nil,
              let c = s.characteristics?.first(where: { $0.uuid == Self.characteristic }),
              c.properties.contains(.write)
        else { return finish(.failure(.serviceMissing)) }
        writeTarget = c
        startJob()
    }

    private func startJob() {
        offset = 0
        onStatus(jobs.count > 1 ? "Enviando etiqueta \(jobIndex + 1) de \(jobs.count)…" : "Enviando a etiqueta…")
        writeNextChunk()
    }

    private func writeNextChunk() {
        guard let peripheral, let writeTarget else { return }
        let job = jobs[jobIndex]
        let size = min(Self.chunkSize, peripheral.maximumWriteValueLength(for: .withResponse), job.count - offset)
        arm(Self.writeTimeout, .writeTimeout)
        peripheral.writeValue(job.subdata(in: offset..<(offset + size)), for: writeTarget, type: .withResponse)
        offset += size
        sentTotal += size
        inFlight = size
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error { return finish(.failure(.writeFailed(error.localizedDescription))) }
        acknowledged += inFlight
        onProgress(jobIndex, Double(acknowledged) / Double(totalBytes))
        if offset < jobs[jobIndex].count { return writeNextChunk() }

        watchdog?.cancel()
        let isLast = jobIndex + 1 == jobs.count
        if isLast || shouldStopAfterCurrent() {
            onStatus("Dados enviados. Finalizando…")
            let printed = jobIndex + 1
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime) { [weak self] in
                self?.finish(.success(printed))
            }
        } else {
            onStatus("Aguardando a impressora terminar a etiqueta \(jobIndex + 1)…")
            jobIndex += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.pauseBetweenLabels) { [weak self] in
                guard let self, !self.finished else { return }
                self.startJob()
            }
        }
    }
}
