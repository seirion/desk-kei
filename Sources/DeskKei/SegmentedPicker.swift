import SwiftUI

/// 분할 버튼. 자주 다시 그려지는 화면에 `Picker(.segmented)` 를 바로 두면 그릴 때마다 SwiftUI 내부 객체가 쌓여
/// 앱이 점점 느려진다. 그래서 선택값과 항목이 그대로면 다시 그리지 않는다. 분할 버튼은 이것을 쓴다.
///
/// `onSelect` 는 비교하지 않아 처음에 받은 것이 계속 쓰인다. 값을 복사해 잡지 말고 `@State` 나 객체를 통해 읽어야 한다.
struct SegmentedPicker<Value: Hashable>: View {
    struct Segment: Equatable {
        let value: Value
        let title: String
        var symbol: String? = nil
    }

    var title = ""
    let segments: [Segment]
    let selection: Value
    let onSelect: (Value) -> Void

    var body: some View {
        Content(title: title, segments: segments, selection: selection, onSelect: onSelect).equatable()
    }

    private struct Content: View, Equatable {
        let title: String
        let segments: [Segment]
        let selection: Value
        let onSelect: (Value) -> Void

        static func == (a: Content, b: Content) -> Bool {
            a.title == b.title && a.selection == b.selection && a.segments == b.segments
        }

        var body: some View {
            Picker(title, selection: Binding(get: { selection }, set: onSelect)) {
                ForEach(segments, id: \.value) { segment in
                    if let symbol = segment.symbol {
                        Label(segment.title, systemImage: symbol).tag(segment.value)
                    } else {
                        Text(segment.title).tag(segment.value)
                    }
                }
            }
            .pickerStyle(.segmented)
        }
    }
}
