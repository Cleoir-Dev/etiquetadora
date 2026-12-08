import Foundation

/// Monta o trabalho TSPL de uma etiqueta.
enum TSPL {
    static func job(for bitmap: LabelBitmap) -> Data {
        var job = Data()
        // Modo 1 (OR) é o mesmo que o driver do fabricante usa; depois do CLS
        // tem o mesmo efeito de sobrescrever.
        let header = "SIZE 100 mm,150 mm\r\n"
            + "GAP 2 mm,0 mm\r\n"
            + "DIRECTION 1\r\n"
            + "CLS\r\n"
            + "BITMAP 0,0,\(Label.bytesPerRow),\(Label.heightDots),1,"
        job.append(Data(header.utf8))
        job.append(bitmap.rows)
        job.append(Data("\r\nPRINT 1,1\r\n".utf8))
        return job
    }
}
