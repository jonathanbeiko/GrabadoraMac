# Grabadora Mac

App de barra de menús para macOS 15+ que graba todo el audio que reproduce la Mac.

- Formatos: MP3 (LAME, 128–320 kbps), WAV (16/24-bit), M4A (AAC)
- Modo automático: empieza a grabar al detectar audio y corta tras X segundos de silencio (un archivo por canción/clip)
- Captura con Core Audio process taps. Con interfaces multicanal (p. ej. Universal Audio de 34 canales) toma sólo el par estéreo de macOS, sin mezclar canales, para mantener el nivel original.
- Ajustes: formato, carpeta, umbral, silencio, pre-grabación, duración mínima, abrir al iniciar sesión.

## Compilar

Requiere Xcode Command Line Tools y `brew install lame mpg123` (se enlazan estáticamente).

```bash
./build.sh
```

Instala en `/Applications/Grabadora Mac.app`. La primera vez macOS pide el permiso de **Grabación de audio del sistema**.

## Archivos

- `GrabadoraMac.swift` — toda la app (captura, codificadores, UI)
- `bridge.h` — cabecera de LAME para Swift
- `make_icon.swift` — genera el icono (`AppIcon.icns`)
- `build.sh` — compila, firma (ad-hoc) e instala
