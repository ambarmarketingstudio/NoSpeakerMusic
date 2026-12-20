<div align="center">
  <img src="assets/icon.png" alt="NoSpeaker Music Icon" width="128" height="128" />

  <h1>NoSpeaker Music</h1>
  <p><strong>Convierte el trackpad de tu MacBook en un subwoofer / Epicenter háptico sincronizado en tiempo real con tus bocinas.</strong></p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13%2B%20(14.2%2B%20en%20vivo)-FF7A00?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-1C1C1E?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Swift-SwiftUI%20%2B%20CoreAudio-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Licencia-MIT-34C759?style=flat-square" alt="MIT" />
  </p>

  <p>
    <a href="https://github.com/ambarmarketingstudio/NoSpeakerMusic/releases/latest"><strong>⬇️ Descargar última versión (macOS .zip)</strong></a>
    &nbsp;·&nbsp;
    <a href="https://ambarmx.com"><strong>🌐 ambarmx.com</strong></a>
  </p>
</div>

---

## ✨ Qué hace

**NoSpeaker Music** aprovecha el motor háptico Force Touch de tu MacBook (o Magic Trackpad) para vibrar con los graves, bombos y agudos de cualquier música, película o video **sin silenciar tus bocinas**.

| Función | Descripción |
| :--- | :--- |
| 🎛️ **Modo Epicenter (Para-Bass)** | Procesador tipo car audio: analiza armónicos de bajo/tuba (`Sweep ± Wide/2`) y sintetiza la sub-armónica una octava abajo para restaurar pegada profunda. |
| 🪄 **Auto-EQ en todos los modos** | Ajusta automáticamente el corte y la restauración según el audio en vivo (se puede activar o desactivar con un clic). |
| 🔊 **Bocinas en vivo (`macOS 14.2+`)** | Captura el audio del sistema (Spotify, Apple Music, YouTube, Netflix, etc.) mediante CoreAudio Process Tap sin mutear tus bocinas. |
| 🎵 **Reproductor de archivos** | Reproduce `.mp3`, `.wav`, `.m4a`, `.flac` y `.aac` por bocinas y trackpad simultáneamente. |
| 🎚️ **Volumen Mac opcional** | Sincroniza la intensidad del trackpad con el volumen y `Mute` de tu Mac. |
| 🎹 **Presets + Personalizados** | Incluye *Banda / Corridos*, *Electrónica / EDM*, *Hip-Hop / Urbano*, *Rock / Metal*, *Películas / Cine* y *Suave / Nocturno*, más presets propios guardados. |
| 🔝 **App de barra de menú** | Vive arriba junto al reloj sin ocupar espacio en el Dock; sigue sonando aunque cierres el panel. |

---

## ⬇️ Instalación rápida (Release)

1. Descarga `NoSpeaker-Music-macOS.zip` desde [**Releases**](https://github.com/ambarmarketingstudio/NoSpeakerMusic/releases/latest).
2. Descomprime el archivo y arrastra **`NoSpeaker Music.app`** a tu carpeta **Aplicaciones**.
3. La primera vez, haz **clic derecho > Abrir** (o ve a **Ajustes del Sistema > Privacidad y seguridad > Abrir de todos modos**).
4. Al usar **Bocinas en vivo**, acepta el permiso de **Grabación de audio del sistema**.

---

## ⌨️ Controles y atajos

Para afinar el sonido sin amortiguar el trackpad con el dedo:

- **`+` / `-`** *(o **`↑` / `↓`**)* — sube o baja el control seleccionado.
- **`←` / `→`** — cambia entre **SWEEP**, **WIDE**, **RESTORE**, **Fuerza**, **Punch** y **Umbral**.
- **`R`** — restaura el control seleccionado al valor del preset.
- **`Espacio`** — iniciar / detener.
- **Doble clic** en cualquier perilla o slider — restaura solo ese control.

---

## 🛠️ Compilar desde código fuente

Requiere Xcode o Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/ambarmarketingstudio/NoSpeakerMusic.git
cd NoSpeakerMusic

# Compilar e instalar NoSpeaker Music.app (Universal arm64 + x86_64) en /Applications
./build_app.sh install

# Compilar también la herramienta CLI
./build.sh
```

### Uso por Terminal (CLI)

```sh
./nospeaker --listen                 # Escuchar bocinas en vivo (macOS 14.2+)
./nospeaker --music cancion.mp3      # Reproducir archivo en bocinas + trackpad
--mode bass|highs|both|full          # Modo de frecuencia (por defecto: bass)
--gain 0.45                          # Fuerza 0.05..1.0 (teclas +/- en vivo)
--external                           # Usar Magic Trackpad externo
```

---

## 📋 Requisitos

- MacBook con trackpad **Force Touch** (2015 en adelante) o **Magic Trackpad 2+**.
- **macOS 13+** para la app y reproducción de archivos; **macOS 14.2+** para captura de bocinas en vivo.

---

<p align="center">
  Hecho por <a href="https://ambarmx.com"><strong>Ambar Studio · ambarmx.com</strong></a>
  <br />
  <sub>Licencia MIT · Basado inicialmente en los bindings de <code>MultitouchSupport</code> de <a href="https://github.com/os6/nospeaker">os6/nospeaker</a>.</sub>
</p>
