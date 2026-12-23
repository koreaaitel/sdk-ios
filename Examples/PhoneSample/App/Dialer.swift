import SwiftUI

struct Dialer: View {
  @Bindable var phone: Phone
  @State private var removing = false

  var body: some View {
    NavigationStack {
      VStack(spacing: 24) {
        Spacer(minLength: 0)
        Text(phone.number.isEmpty ? " " : formatted(phone.number))
          .font(.system(size: 38, weight: .regular).monospacedDigit())
          .lineLimit(1).minimumScaleFactor(0.5)
          .frame(maxWidth: .infinity, minHeight: 48)
          .accessibilityLabel(phone.number.isEmpty ? "입력한 번호 없음" : phone.number)
          .contextMenu {
            Button("붙여넣기", systemImage: "doc.on.clipboard") {
              let digits = (UIPasteboard.general.string ?? "").filter { $0.isASCII && $0.isNumber }
              phone.number = String(digits.prefix(11))
            }
          }
        Keypad { digit in
          if digit.allSatisfy(\.isNumber), phone.number.count < 11 { phone.number += digit }
        }
        HStack {
          Color.clear.frame(width: 76, height: 76)
          Button {
            Task { await phone.dial() }
          } label: {
            ZStack {
              Circle().fill(.green)
              if phone.preparing {
                ProgressView().tint(.white)
              } else {
                Image(systemName: "phone.fill").font(.title).foregroundStyle(.white)
              }
            }
            .frame(width: 76, height: 76)
          }
          .disabled(phone.preparing || phone.number.isEmpty)
          .accessibilityLabel("전화 걸기")
          .padding(.horizontal, 24)
          Button {
            phone.number = String(phone.number.dropLast())
          } label: {
            Image(systemName: "delete.left").font(.title2).frame(width: 76, height: 76)
          }
          .foregroundStyle(.secondary)
          .opacity(phone.number.isEmpty ? 0 : 1)
          .disabled(phone.number.isEmpty)
          .accessibilityLabel("지우기")
        }
      }
      .padding(.horizontal).padding(.bottom, 20)
      .navigationTitle("키패드").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        Menu("내 번호", systemImage: "person.crop.circle") {
          Section(phone.maskedCaller.map { "상대방에게 \($0) 표시" } ?? "내 010 번호 등록됨") {
            Button("번호 등록 해제", role: .destructive) { removing = true }
          }
        }
      }
      .confirmationDialog("번호 등록을 해제할까요?", isPresented: $removing, titleVisibility: .visible) {
        Button("등록 해제", role: .destructive) { Task { await phone.forgetRegistration() } }
      } message: {
        Text("다시 전화하려면 번호를 새로 등록해야 합니다.")
      }
    }
  }
}

struct Keypad: View {
  let press: (String) -> Void
  private let keys = [
    ("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
    ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", ""), ("0", ""), ("#", ""),
  ]

  var body: some View {
    LazyVGrid(columns: Array(repeating: GridItem(.fixed(76), spacing: 24), count: 3), spacing: 14) {
      ForEach(keys, id: \.0) { key, letters in
        Button {
          press(key)
        } label: {
          VStack(spacing: 0) {
            Text(key).font(.system(size: 34))
            if !letters.isEmpty { Text(letters).font(.system(size: 10, weight: .semibold)).tracking(2) }
          }
          .frame(width: 76, height: 76)
          .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(key)
      }
    }
  }
}

struct CallScreen: View {
  let phone: Phone
  let call: Phone.Session
  @State private var showsKeypad = false

  var body: some View {
    VStack(spacing: 28) {
      VStack(spacing: 8) {
        Text(formatted(call.number)).font(.largeTitle).lineLimit(1).minimumScaleFactor(0.5)
        if let start = call.connectedAt {
          Text(start, style: .timer).monospacedDigit().foregroundStyle(.secondary)
        } else {
          Text("거는 중").foregroundStyle(.secondary)
        }
        if let caller = phone.maskedCaller {
          Text("상대방에게 \(caller) 표시").font(.footnote).foregroundStyle(.secondary)
        }
      }
      .padding(.top, 48)
      Spacer()
      if showsKeypad { Keypad { phone.send(digit: $0) } }
      HStack(spacing: 24) {
        control("소리 끔", "mic.slash.fill", on: phone.muted) { phone.toggleMute() }
        control("키패드", "circle.grid.3x3.fill", on: showsKeypad) { showsKeypad.toggle() }
        control("스피커", "speaker.wave.3.fill", on: phone.speaker) { phone.toggleSpeaker() }
      }
      .disabled(call.connectedAt == nil)
      Button {
        phone.hangUp()
      } label: {
        Image(systemName: "phone.down.fill").font(.title).foregroundStyle(.white)
          .frame(width: 76, height: 76).background(.red, in: Circle())
      }
      .accessibilityLabel("통화 종료")
      .padding(.bottom, 32)
    }
    .padding(.horizontal)
  }

  private func control(
    _ title: String, _ image: String, on: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 8) {
        Image(systemName: image).font(.title2)
          .foregroundStyle(on ? Color(uiColor: .systemBackground) : .primary)
          .frame(width: 76, height: 76)
          .background(on ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary), in: Circle())
        Text(title).font(.caption)
      }
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(on ? .isSelected : [])
  }
}

/// 01012345678 → 010-1234-5678
private func formatted(_ number: String) -> String {
  let head = number.hasPrefix("02") ? 2 : 3
  guard number.hasPrefix("0"), number.count > head else { return number }
  let rest = number.dropFirst(head)
  guard rest.count > 4 else { return number.prefix(head) + "-" + rest }
  let middle = rest.count > 7 ? 4 : 3
  return [number.prefix(head), rest.prefix(middle), rest.dropFirst(middle)].joined(separator: "-")
}
