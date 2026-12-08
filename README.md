# Etiquetadora

(Antes chamado "Etiqueta Shopee". O identificador do pacote continua `local.cleoir.etiquetashopee`, para manter a permissão de Bluetooth.)

App para macOS que imprime etiquetas na impressora térmica Oasis 203 dpi (TSPL, 100 x 150 mm) por **Bluetooth LE**, sem cabo e sem fila de impressão do macOS.

- **Modo Shopee:** arraste o PDF da Shopee (A4) sobre o ícone ou a janela. O app recorta a etiqueta, gera o bitmap e confere se os códigos QR e Code 128 continuam legíveis antes de imprimir.
- **Modo genérico:** qualquer PDF (uma etiqueta por página) ou imagem (PNG, JPG, HEIC, TIFF, GIF, BMP…; uma etiqueta). Imagens abertas no app vão sempre para este modo. Um PDF aberto no app vai para este modo quando nenhuma página é reconhecida como etiqueta ou DACE da Shopee (se ao menos uma for, o arquivo inteiro segue o modo Shopee, como antes). Pelo tamanho físico (PDF: crop box; imagem: DPI do arquivo, ou 72):
  - cabe em pé em 100 x 150 mm: sai em tamanho real, encostada no topo e centralizada na horizontal;
  - só cabe deitada: girada 90° (topo à esquerda) e em tamanho real, no topo e centralizada;
  - não cabe: girada se for deitada e reduzida para caber com margem de 1,5 mm, centralizada.

## Compilar

```sh
./build.sh            # instala em /Applications
```

Só precisa do `swiftc` (Xcode Command Line Tools). Depois de recompilar, o macOS pode pedir de novo a permissão de Bluetooth.

## Linha de comando

```sh
APP="/Applications/Etiquetadora.app"
"$APP/Contents/MacOS/Etiquetadora" --simular arquivo.pdf pasta              # Shopee: PNG + TSPL, sem Bluetooth
"$APP/Contents/MacOS/Etiquetadora" --simular-janela arquivo pasta           # mesma escolha Shopee/genérico da janela
"$APP/Contents/MacOS/Etiquetadora" --generico-simular arquivo pasta         # genérico (PDF ou imagem): PNG + TSPL
open -n -W -a "$APP" --stdout log.txt --args --generico arquivo.pdf         # genérico: imprime via BLE
```

Rode a impressão com `open`, para o macOS usar a permissão de Bluetooth do próprio app.
