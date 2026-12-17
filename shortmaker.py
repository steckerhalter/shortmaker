#!/usr/bin/env python3
"""
Shortmaker — a small PySide6 front-end for split-video.sh.

Splits a long video into <= 2:59 parts, each starting with a title card,
named "<Title> N of M.mp4".  The title comes from the source filename; the
author is mandatory.

Requirements: python3-pyside6.qtwidgets (Debian 13: apt install
python3-pyside6.qtwidgets), ffmpeg and ffprobe.
"""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
from pathlib import Path

from PySide6.QtCore import QProcess, QSettings, Qt, QTimer, QUrl
from PySide6.QtGui import QDesktopServices, QIcon
from PySide6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QDoubleSpinBox,
    QFileDialog,
    QFormLayout,
    QGridLayout,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMainWindow,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QPushButton,
    QSpinBox,
    QVBoxLayout,
    QWidget,
)

APP_DIR = Path(__file__).resolve().parent
SCRIPT = APP_DIR / "split-video.sh"
ICON = APP_DIR / "shortmaker.svg"
SETTINGS_ORG = "Pompadou"
SETTINGS_APP = "Shortmaker"
PRESETS = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow"]


def human_duration(seconds: float) -> str:
    seconds = int(round(seconds))
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def probe_video(path: Path) -> dict:
    """Return duration/width/height/fps/audio info for a video file."""
    cmd = [
        "ffprobe", "-v", "error",
        "-show_entries", "format=duration:stream=codec_type,width,height,avg_frame_rate",
        "-of", "json", str(path),
    ]
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip() or "ffprobe failed")
    data = json.loads(out.stdout or "{}")
    dur = float(data.get("format", {}).get("duration", 0) or 0)
    info = {"duration": dur, "width": None, "height": None, "fps": None, "audio": False}
    for st in data.get("streams", []):
        if st.get("codec_type") == "video" and info["width"] is None:
            info["width"] = st.get("width")
            info["height"] = st.get("height")
            rate = st.get("avg_frame_rate") or "0/0"
            try:
                num, den = rate.split("/")
                info["fps"] = float(num) / float(den) if float(den) else 0.0
            except (ValueError, ZeroDivisionError):
                info["fps"] = 0.0
        elif st.get("codec_type") == "audio":
            info["audio"] = True
    return info


class MainWindow(QMainWindow):
    def __init__(self) -> None:
        super().__init__()
        self.setWindowTitle("Shortmaker")
        if ICON.exists():
            self.setWindowIcon(QIcon(str(ICON)))
        self.setAcceptDrops(True)
        self.resize(780, 680)

        self.settings = QSettings(SETTINGS_ORG, SETTINGS_APP)
        self.proc: QProcess | None = None
        self.parts_total = 0
        self.parts_done = 0
        self.out_dir: Path | None = None
        self._kill_timer: QTimer | None = None
        self._cancelled = False

        self._build_ui()
        self._load_settings()
        self._update_title()

    # ---- UI ----------------------------------------------------------------
    def _build_ui(self) -> None:
        central = QWidget(self)
        root = QVBoxLayout(central)
        root.setContentsMargins(14, 14, 14, 14)
        root.setSpacing(10)

        source_row = QHBoxLayout()
        self.source_edit = QLineEdit()
        self.source_edit.setPlaceholderText("Choose a video, or drop one here…")
        self.source_edit.textChanged.connect(self._on_source_changed)
        self.browse_source_btn = QPushButton("Browse…")
        self.browse_source_btn.clicked.connect(self._browse_source)
        source_row.addWidget(QLabel("Video:"))
        source_row.addWidget(self.source_edit, 1)
        source_row.addWidget(self.browse_source_btn)
        root.addLayout(source_row)

        self.info_label = QLabel("No video selected.")
        self.info_label.setStyleSheet("color: palette(mid);")
        root.addWidget(self.info_label)

        form = QFormLayout()
        self.title_edit = QLineEdit()
        self.title_edit.setPlaceholderText("Defaults to the filename")
        self.title_edit.setToolTip("Shown on the title card and used in the part filenames.")
        form.addRow("Title:", self.title_edit)
        self.author_edit = QLineEdit()
        self.author_edit.setPlaceholderText("Required — shown on the title card")
        form.addRow("Author:", self.author_edit)

        out_row = QHBoxLayout()
        self.outdir_edit = QLineEdit()
        self.outdir_edit.setPlaceholderText("Same folder as the video")
        self.browse_outdir_btn = QPushButton("Browse…")
        self.browse_outdir_btn.clicked.connect(self._browse_outdir)
        out_row.addWidget(self.outdir_edit, 1)
        out_row.addWidget(self.browse_outdir_btn)
        form.addRow("Output folder:", out_row)
        root.addLayout(form)

        opts = QGroupBox("Options")
        grid = QGridLayout(opts)
        self.skip_spin = QDoubleSpinBox()
        self.skip_spin.setDecimals(2)
        self.skip_spin.setRange(0.0, 3600.0)
        self.skip_spin.setSingleStep(0.5)
        self.skip_spin.setSuffix(" s")
        self.skip_spin.setToolTip("Drop this many seconds from the start (e.g. a black/silent lead-in).")
        grid.addWidget(QLabel("Skip start:"), 0, 0)
        grid.addWidget(self.skip_spin, 0, 1)

        self.max_spin = QSpinBox()
        self.max_spin.setRange(30, 3600)
        self.max_spin.setSuffix(" s")
        self.max_spin.setToolTip("Maximum length of a part including the card (179 s = 2:59).")
        grid.addWidget(QLabel("Max part length:"), 0, 2)
        grid.addWidget(self.max_spin, 0, 3)

        self.card_spin = QDoubleSpinBox()
        self.card_spin.setDecimals(2)
        self.card_spin.setRange(1.0, 15.0)
        self.card_spin.setSingleStep(0.5)
        self.card_spin.setSuffix(" s")
        grid.addWidget(QLabel("Title card:"), 1, 0)
        grid.addWidget(self.card_spin, 1, 1)

        self.crf_spin = QSpinBox()
        self.crf_spin.setRange(0, 51)
        self.crf_spin.setToolTip("x264 quality: lower is better, 20 is a good default.")
        grid.addWidget(QLabel("Quality (CRF):"), 1, 2)
        grid.addWidget(self.crf_spin, 1, 3)

        self.preset_combo = QComboBox()
        self.preset_combo.addItems(PRESETS)
        grid.addWidget(QLabel("Encoder preset:"), 2, 2)
        grid.addWidget(self.preset_combo, 2, 3)

        self.plain_check = QCheckBox("Plain black title card")
        self.plain_check.setToolTip("Off: title over a blurred still from the part (better cover image).")
        grid.addWidget(self.plain_check, 3, 0, 1, 2)

        self.force_check = QCheckBox("Overwrite existing parts")
        grid.addWidget(self.force_check, 3, 2, 1, 2)
        root.addWidget(opts)

        btn_row = QHBoxLayout()
        self.start_btn = QPushButton("Start")
        self.start_btn.setDefault(True)
        self.start_btn.clicked.connect(self.start)
        self.cancel_btn = QPushButton("Cancel")
        self.cancel_btn.setEnabled(False)
        self.cancel_btn.clicked.connect(self.cancel)
        self.open_btn = QPushButton("Open folder")
        self.open_btn.setEnabled(False)
        self.open_btn.clicked.connect(self._open_output)
        btn_row.addWidget(self.start_btn)
        btn_row.addWidget(self.cancel_btn)
        btn_row.addStretch(1)
        btn_row.addWidget(self.open_btn)
        root.addLayout(btn_row)

        self.progress = QProgressBar()
        self.progress.setRange(0, 100)
        self.progress.setValue(0)
        self.progress.setTextVisible(False)
        root.addWidget(self.progress)

        self.status_label = QLabel("Ready.")
        root.addWidget(self.status_label)

        self.log = QPlainTextEdit()
        self.log.setReadOnly(True)
        self.log.setPlaceholderText("Output of split-video.sh will appear here.")
        mono = self.log.font()
        mono.setFamilies(["DejaVu Sans Mono", "monospace"])
        self.log.setFont(mono)
        root.addWidget(self.log, 1)

        self.setCentralWidget(central)

    # ---- settings ----------------------------------------------------------
    def _load_settings(self) -> None:
        s = self.settings
        self.author_edit.setText(s.value("author", "", str))
        self.outdir_edit.setText(s.value("outdir", "", str))
        self.skip_spin.setValue(s.value("skip", 0.0, float))
        self.max_spin.setValue(s.value("max", 179, int))
        self.card_spin.setValue(s.value("card", 3.0, float))
        self.crf_spin.setValue(s.value("crf", 20, int))
        preset = s.value("preset", "fast", str)
        if preset in PRESETS:
            self.preset_combo.setCurrentText(preset)
        self.plain_check.setChecked(s.value("plain_card", False, bool))
        self.force_check.setChecked(s.value("force", False, bool))

    def _save_settings(self) -> None:
        s = self.settings
        s.setValue("author", self.author_edit.text().strip())
        s.setValue("outdir", self.outdir_edit.text().strip())
        s.setValue("skip", self.skip_spin.value())
        s.setValue("max", self.max_spin.value())
        s.setValue("card", self.card_spin.value())
        s.setValue("crf", self.crf_spin.value())
        s.setValue("preset", self.preset_combo.currentText())
        s.setValue("plain_card", self.plain_check.isChecked())
        s.setValue("force", self.force_check.isChecked())

    def closeEvent(self, event) -> None:  # noqa: N802 (Qt naming)
        if self.proc is not None:
            if QMessageBox.question(
                self, "Quit", "Encoding is still running. Stop it and quit?"
            ) != QMessageBox.StandardButton.Yes:
                event.ignore()
                return
            self._kill_process()
        self._save_settings()
        super().closeEvent(event)

    # ---- source handling ---------------------------------------------------
    def _browse_source(self) -> None:
        path, _ = QFileDialog.getOpenFileName(
            self, "Choose a video", str(Path(self.source_edit.text() or Path.home())),
            "Videos (*.mp4 *.mkv *.mov *.m4v *.webm);;All files (*)",
        )
        if path:
            self.source_edit.setText(path)

    def _browse_outdir(self) -> None:
        start = self.outdir_edit.text() or str(Path(self.source_edit.text()).parent if self.source_edit.text() else Path.home())
        path = QFileDialog.getExistingDirectory(self, "Output folder", start)
        if path:
            self.outdir_edit.setText(path)

    def _on_source_changed(self, _text: str) -> None:
        self._update_title()
        self._probe_source()

    def _update_title(self) -> None:
        src = self.source_edit.text().strip()
        self.title_edit.setText(Path(src).stem if src else "")

    def _probe_source(self) -> None:
        src = self.source_edit.text().strip()
        if not src or not Path(src).is_file():
            self.info_label.setText("No video selected." if not src else "File not found.")
            return
        try:
            info = probe_video(Path(src))
        except Exception as exc:  # noqa: BLE001
            self.info_label.setText(f"Could not read video: {exc}")
            return
        parts = [human_duration(info["duration"])]
        if info["width"] and info["height"]:
            parts.append(f"{info['width']}×{info['height']}")
        if info["fps"]:
            parts.append(f"{info['fps']:.2f} fps")
        if not info["audio"]:
            parts.append("no audio (silent track will be added)")
        self.info_label.setText(" · ".join(parts))

    def dragEnterEvent(self, event) -> None:  # noqa: N802
        if event.mimeData().hasUrls() and any(u.isLocalFile() for u in event.mimeData().urls()):
            event.acceptProposedAction()

    def dropEvent(self, event) -> None:  # noqa: N802
        for url in event.mimeData().urls():
            if url.isLocalFile():
                self.source_edit.setText(url.toLocalFile())
                break

    # ---- run ---------------------------------------------------------------
    def build_args(self) -> list[str]:
        src = self.source_edit.text().strip()
        title = self.title_edit.text().strip()
        args = [str(SCRIPT), src, "--author", self.author_edit.text().strip()]
        if title:
            args += ["--title", title]
        out = self.outdir_edit.text().strip()
        if out:
            args += ["--outdir", out]
        if self.skip_spin.value() > 0:
            args += ["--skip-start", f"{self.skip_spin.value():.3f}"]
        if self.max_spin.value() != 179:
            args += ["--max", str(self.max_spin.value())]
        if abs(self.card_spin.value() - 3.0) > 1e-9:
            args += ["--card", f"{self.card_spin.value():.3f}"]
        if self.crf_spin.value() != 20:
            args += ["--crf", str(self.crf_spin.value())]
        if self.preset_combo.currentText() != "fast":
            args += ["--preset", self.preset_combo.currentText()]
        if self.plain_check.isChecked():
            args.append("--plain-card")
        if self.force_check.isChecked():
            args.append("--force")
        return args

    def start(self) -> None:
        src = self.source_edit.text().strip()
        author = self.author_edit.text().strip()
        if not src or not Path(src).is_file():
            QMessageBox.warning(self, "Shortmaker", "Please choose an existing video file.")
            return
        if not author:
            QMessageBox.warning(self, "Shortmaker", "An author is required (shown on the title card).")
            self.author_edit.setFocus()
            return
        title = self.title_edit.text().strip()
        if not title:
            QMessageBox.warning(self, "Shortmaker", "The title must not be empty.")
            self.title_edit.setFocus()
            return
        if not SCRIPT.is_file():
            QMessageBox.critical(self, "Shortmaker", f"Script not found:\n{SCRIPT}")
            return
        for tool in ("ffmpeg", "ffprobe", "bash"):
            if shutil.which(tool) is None:
                QMessageBox.critical(self, "Shortmaker", f"'{tool}' was not found in PATH.")
                return
        if self.max_spin.value() <= self.card_spin.value() + 1:
            QMessageBox.warning(self, "Shortmaker", "Max part length must be larger than the title card.")
            return
        out = self.outdir_edit.text().strip()
        self.out_dir = Path(out) if out else Path(src).parent

        self.log.clear()
        self.log.appendPlainText("$ bash " + " ".join(self.build_args()))
        self.log.appendPlainText("")
        self.progress.setValue(0)
        self.parts_total = self.parts_done = 0
        self._cancelled = False
        self.status_label.setText("Starting…")
        self.start_btn.setEnabled(False)
        self.cancel_btn.setEnabled(True)
        self.open_btn.setEnabled(False)

        self.proc = QProcess(self)
        self.proc.setProcessChannelMode(QProcess.ProcessChannelMode.MergedChannels)
        try:
            self.proc.setChildProcessModifier(self._child_setup)
        except AttributeError:  # older Qt
            pass
        self.proc.readyReadStandardOutput.connect(self._read_output)
        self.proc.finished.connect(self._finished)
        self.proc.errorOccurred.connect(self._process_error)
        self.proc.start("bash", self.build_args())

    @staticmethod
    def _child_setup() -> None:
        """Run the script in its own process group so Cancel can stop ffmpeg too."""
        try:
            os.setsid()
        except OSError:
            pass

    def _read_output(self) -> None:
        if not self.proc:
            return
        data = bytes(self.proc.readAllStandardOutput()).decode("utf-8", "replace")
        if not data:
            return
        self.log.moveCursor(self.log.textCursor().MoveOperation.End)
        self.log.insertPlainText(data)
        self.log.moveCursor(self.log.textCursor().MoveOperation.End)
        for line in data.splitlines():
            line = line.strip()
            if line.startswith("parts"):
                try:
                    self.parts_total = int(line.split(":")[1].split()[0])
                except (ValueError, IndexError):
                    pass
            elif line.startswith("[") and "]" in line and "/" in line[:8]:
                try:
                    i = int(line[1:line.index("]")].split("/")[0])
                    self.parts_done = max(0, i - 1)
                    self._update_progress()
                except ValueError:
                    pass
            elif line.startswith("done:"):
                self.parts_done += 1
                self._update_progress()
            elif line.startswith("finished"):
                self._update_progress()

    def _update_progress(self) -> None:
        total = self.parts_total or 0
        if total:
            self.progress.setValue(min(100, int(100 * self.parts_done / total)))
            self.status_label.setText(f"Working… {self.parts_done}/{total} parts done")
        elif self.parts_done:
            self.progress.setValue(min(95, self.progress.value() + 5))
            self.status_label.setText(f"Working… {self.parts_done} part(s) done")

    def _finished(self, code: int, _status) -> None:
        if self._cancelled:
            self.status_label.setText("Cancelled.")
            self.log.appendPlainText("\nCancelled.")
        elif code == 0:
            self.progress.setValue(100)
            self.status_label.setText("Done.")
            self.open_btn.setEnabled(True)
            if self.out_dir:
                self.log.appendPlainText(f"\nFinished. Parts are in {self.out_dir}")
        else:
            self.status_label.setText(f"Failed (exit code {code}). See the log above.")
        self.start_btn.setEnabled(True)
        self.cancel_btn.setEnabled(False)
        self.proc = None
        self._kill_timer = None

    def _process_error(self, _err) -> None:
        self.status_label.setText("Could not start the script. See the log.")

    def cancel(self) -> None:
        if self.proc is None:
            return
        self._cancelled = True
        self.status_label.setText("Cancelling…")
        self._kill_process()

    def _kill_process(self) -> None:
        if self.proc is None:
            return
        pid = self.proc.processId()
        if pid:
            try:
                os.killpg(pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError, OSError):
                self.proc.terminate()
        self.cancel_btn.setEnabled(False)
        # if it does not stop on its own, force it
        self._kill_timer = QTimer(self)
        self._kill_timer.setSingleShot(True)
        self._kill_timer.timeout.connect(self._force_kill)
        self._kill_timer.start(4000)

    def _force_kill(self) -> None:
        if self.proc is None:
            return
        pid = self.proc.processId()
        if pid:
            try:
                os.killpg(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError, OSError):
                self.proc.kill()

    def _open_output(self) -> None:
        if self.out_dir and self.out_dir.is_dir():
            QDesktopServices.openUrl(QUrl.fromLocalFile(str(self.out_dir)))


def main() -> int:
    app = QApplication(sys.argv)
    app.setApplicationName("Shortmaker")
    app.setOrganizationName(SETTINGS_ORG)
    win = MainWindow()
    if len(sys.argv) > 1 and Path(sys.argv[1]).is_file():
        win.source_edit.setText(sys.argv[1])
    win.show()
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
