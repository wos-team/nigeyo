import CoreImage.CIFilterBuiltins
import SwiftUI

/// Things a person may need to tell helpers. Shared by help cards and SOS (ids match aws/community.mjs NEEDS).
enum HelpNeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case injured, medicine, chronic, hearing, wheelchair, allergy, noJapanese, lostFamily
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .injured: "bandage.fill"
        case .medicine: "pills.fill"
        case .chronic: "heart.text.square.fill"
        case .hearing: "ear.trianglebadge.exclamationmark"
        case .wheelchair: "figure.roll"
        case .allergy: "allergens"
        case .noJapanese: "character.bubble.fill"
        case .lostFamily: "person.fill.questionmark"
        }
    }
    /// Short label in the reader's language.
    var labelKey: String { "help.need.\(rawValue)" }
    /// Full sentence shown to a helper (also shown in Japanese).
    var sentenceKey: String { "help.need.\(rawValue).say" }
}

extension SettingsStore {
    /// Needs the person chose for their help QR and SOS (never sent anywhere until they send an SOS).
    var helpNeeds: [HelpNeed] {
        get { (UserDefaults.standard.stringArray(forKey: "nigeyo.helpNeeds") ?? []).compactMap(HelpNeed.init) }
        set { UserDefaults.standard.set(newValue.map(\.rawValue), forKey: "nigeyo.helpNeeds") }
    }
}

/// 119 / 110 buttons with a confirmation, used on help cards and SOS.
struct EmergencyCallButtons: View {
    var strings: Strings
    @Environment(\.openURL) private var openURL
    @State private var pending: String?

    var body: some View {
        let t = strings
        HStack(spacing: 12) {
            callButton(number: "119", title: t["help.call119"], subtitle: t["help.call119Body"])
            callButton(number: "110", title: t["help.call110"], subtitle: t["help.call110Body"])
        }
        .confirmationDialog(t("help.callConfirm", ["number": pending ?? ""]), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            if let pending {
                Button(t("help.callNow", ["number": pending])) { if let url = URL(string: "tel://\(pending)") { openURL(url) } }
            }
            Button(t["common.cancel"], role: .cancel) {}
        }
    }

    private func callButton(number: String, title: String, subtitle: String) -> some View {
        Button { pending = number } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(number, systemImage: "phone.fill").nFont(22, .bold)
                Text(title).nFont(13, .bold)
                Text(subtitle).nFont(11).opacity(0.85).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Color.white)
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(Color.danger, in: RoundedRectangle(cornerRadius: Radius.card))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(number) \(title)")
    }
}

struct HelpCardsView: View {
    @Environment(AppModel.self) private var model
    @State private var shown: HelpNeed?
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        let t = model.strings
        Screen(navTitle: t["help.nav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["help.emergencyEyebrow"])
            EmergencyCallButtons(strings: t)
            Eyebrow(t["help.cardsEyebrow"]).padding(.top, 8)
            ScreenTitle(t["help.title"])
            BodyText(t["help.body"])
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(HelpNeed.allCases) { need in
                    Tile(title: t[need.labelKey], symbol: need.symbol) { shown = need }
                }
            }
            RowCard(icon: "qrcode", title: t["help.qrTitle"], subtitle: t["help.qrBody"]) { model.homePath.append(.helpQR) }
        } actions: {
            Footnote(t["help.footnote"])
        }
        .fullScreenCover(item: $shown) { need in
            HelpCardDetail(need: need, strings: t, japanese: model.japaneseStrings) { shown = nil }
        }
    }
}

/// Full-screen card to show a helper: Japanese large, the reader's language below, Japanese read-aloud.
struct HelpCardDetail: View {
    var need: HelpNeed
    var strings: Strings
    var japanese: Strings
    var onClose: () -> Void

    var body: some View {
        let t = strings
        let showsTranslation = t.languageId.rawValue != "ja"
        Screen(background: .white) {
            HStack {
                Spacer()
                Button(t["common.close"], action: onClose).nFont(15, .bold).foregroundStyle(Color.ink).frame(minWidth: 44, minHeight: 44)
            }
            Image(systemName: need.symbol).font(.system(size: 96, weight: .semibold)).foregroundStyle(Color.ink)
                .frame(maxWidth: .infinity).padding(.vertical, 24).accessibilityHidden(true)
            Text(japanese[need.sentenceKey]).nFont(32, .bold).foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if showsTranslation {
                Text(t[need.sentenceKey]).nFont(20).foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        } actions: {
            SpeakButton(title: t["help.readJapanese"], stopTitle: t["speech.stop"], text: japanese[need.sentenceKey],
                        language: "ja", id: "help.\(need.rawValue)", kind: .primary)
            Footnote(t["help.showHint"])
        }
        .onDisappear { SpeechService.shared.stop() }
    }
}

/// Choose needs and show them as a QR code any phone camera reads as plain Japanese text.
struct HelpQRView: View {
    @Environment(AppModel.self) private var model
    @State private var selected: Set<HelpNeed> = []

    var body: some View {
        let t = model.strings
        let chosen = HelpNeed.allCases.filter(selected.contains)
        let payload = ([model.japaneseStrings["help.qrHeader"]] + chosen.map { "・" + model.japaneseStrings[$0.sentenceKey] }).joined(separator: "\n")
        Screen(navTitle: t["help.qrTitle"], onBack: { model.homePath.removeLast() }) {
            BodyText(t["help.qrExplain"])
            ForEach(HelpNeed.allCases) { need in
                RowCard(icon: need.symbol, title: t[need.labelKey], accessory: .radio(selected.contains(need)),
                        background: selected.contains(need) ? .orangeSoft : .white) {
                    if selected.contains(need) { selected.remove(need) } else { selected.insert(need) }
                    model.settings.helpNeeds = HelpNeed.allCases.filter(selected.contains)
                }
            }
            if !chosen.isEmpty {
                Card {
                    if let image = QRCode.image(payload) {
                        Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                            .frame(maxWidth: 240).frame(maxWidth: .infinity).padding(.vertical, 8)
                            .accessibilityLabel(t["help.qrA11y"])
                    }
                    Text(payload).nFont(13).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: {
            Footnote(t["help.qrFootnote"])
        }
        .onAppear { selected = Set(model.settings.helpNeeds) }
    }
}

enum QRCode {
    static func image(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
