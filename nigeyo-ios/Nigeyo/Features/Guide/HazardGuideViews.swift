import SwiftUI

/// Flood, landslide and fire guides. In-app only: the shared `Hazard` wire enum (lock screen, server,
/// Android) stays earthquake/tsunami until those alerts are received.
enum GuideHazard: String, CaseIterable, Hashable {
    case flood, landslide, fire

    /// Step ids in order; text keys are hazardGuide.<hazard>.<step>.title / .body.
    var steps: [(id: String, pictogram: String)] {
        switch self {
        case .flood: [("evacuateEarly", "flood-evacuate-early"), ("upperFloor", "upper-floor"), ("avoidWater", "flood-avoid-water")]
        case .landslide: [("signs", "landslide-signs"), ("moveAway", "landslide-move-away"), ("upperFloor", "upper-floor")]
        case .fire: [("alert", "fire-alert"), ("lowSmoke", "fire-low-smoke"), ("closeDoor", "fire-close-door")]
        }
    }

    var pictogram: String { steps[0].pictogram }
}

struct HazardGuideListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let t = model.strings
        Screen(navTitle: t["hazardGuide.nav"], onBack: { model.homePath.removeLast() }) {
            Eyebrow(t["hazardGuide.eyebrow"])
            ScreenTitle(t["hazardGuide.title"])
            BodyText(t["hazardGuide.body"])
            ForEach(GuideHazard.allCases, id: \.self) { hazard in
                PictogramRow(pictogram: hazard.pictogram, title: t["hazardGuide.\(hazard.rawValue).name"],
                             subtitle: t["hazardGuide.\(hazard.rawValue).summary"]) {
                    model.homePath.append(.hazardGuide(hazard))
                }
            }
            PictogramRow(pictogram: "protect-head", title: t["hazardGuide.earthquake.name"], subtitle: t["hazardGuide.earthquakeHint"]) {
                model.homePath.append(.practice)
            }
        } actions: {
            Footnote(t["hazardGuide.source"])
        }
    }
}

struct HazardGuideView: View {
    @Environment(AppModel.self) private var model
    var hazard: GuideHazard
    @State private var index = 0

    var body: some View {
        let t = model.strings
        let steps = hazard.steps
        let step = steps[index]
        let key = "hazardGuide.\(hazard.rawValue).\(step.id)"
        Screen(background: .orangeSoft, navTitle: t["hazardGuide.\(hazard.rawValue).name"],
               counter: t("common.stepCounter", ["current": String(index + 1), "total": String(steps.count)]),
               onBack: { SpeechService.shared.stop(); model.homePath.removeLast() }) {
            ScreenTitle(t["\(key).title"])
            Pictogram(name: step.pictogram, size: 180, label: t["\(key).title"])
                .frame(maxWidth: .infinity).padding(.vertical, 20)
            Text(t["\(key).body"]).nFont(17).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
        } actions: {
            SpeakButton(title: t["speech.readAloud"], stopTitle: t["speech.stop"],
                        text: t["\(key).title"] + "\n" + t["\(key).body"], language: t.languageId.rawValue, id: key)
            HStack(spacing: 12) {
                if index > 0 {
                    NButton(t["common.back"], kind: .secondary) { SpeechService.shared.stop(); index -= 1 }
                }
                if index < steps.count - 1 {
                    NButton(t["hazardGuide.next"]) { SpeechService.shared.stop(); index += 1 }
                } else {
                    NButton(t["common.done"]) { SpeechService.shared.stop(); model.homePath.removeLast() }
                }
            }
        }
        .onDisappear { SpeechService.shared.stop() }
    }
}
