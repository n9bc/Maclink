import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Log

struct LogView: View {
    @EnvironmentObject var model: AppModel
    /// Przewijanie do najnowszych wpisów; wyłączone pozwala spokojnie czytać starsze.
    @AppStorage("Maclink.logFollow") private var follow = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Log")
                    .font(.headline)
                Spacer()
                Toggle(L("Przewijaj do końca"), isOn: $follow)
                    .toggleStyle(.checkbox)
                    .help(L("Pokazuj najnowsze wpisy logu. Wyłącz, żeby czytać starsze."))
                Button(L("Zapisz do pliku…")) { saveLog() }
                Button(L("Wyczyść")) { model.clearLog() }
            }
            .padding(10)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.visibleLogText)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                    Color.clear
                        .frame(height: 1)
                        .id("koniec")
                }
                .onChange(of: model.logVersion) { _ in
                    if follow {
                        proxy.scrollTo("koniec", anchor: .bottom)
                    }
                }
                .onChange(of: follow) { on in
                    if on {
                        proxy.scrollTo("koniec", anchor: .bottom)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    /// Zapisuje cały log (nie tylko widoczną część) do pliku tekstowego.
    @MainActor
    private func saveLog() {
        let panel = NSSavePanel()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        panel.nameFieldStringValue = "maclink-log-\(formatter.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try model.fullLogText.write(to: url, atomically: true, encoding: .utf8)
                model.addLog("APP", L("log zapisany: %@", url.path))
            } catch {
                model.addLog("APP", L("BŁĄD zapisu logu: %@", error.localizedDescription))
            }
        }
    }
}
