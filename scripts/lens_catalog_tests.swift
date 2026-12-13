// 焦段兼容离线测试：模拟不同机型的虚拟多摄参数，检查焦段目录、AI 提示词候选和返回值校验。
// 运行：scripts/run_lens_tests.sh
import Foundation

var failures = 0
var passes = 0
func check(_ condition: Bool, _ message: String) {
    if condition { passes += 1 } else { failures += 1; print("FAIL: \(message)") }
}

/// 提示词里出现的所有 "数字x" 倍率。
func lensTokens(_ text: String) -> Set<String> {
    let regex = try! NSRegularExpression(pattern: #"(?<![\d.])\d+(?:\.\d+)?x"#)
    let range = NSRange(text.startIndex..., in: text)
    return Set(regex.matches(in: text, range: range).map { String(text[Range($0.range, in: text)!]) })
}

struct Device {
    let name: String
    let hasUltraWide: Bool
    let hasTelephoto: Bool
    let switchOvers: [Double]
    let expected: [String]
    let tele: String?
}

let devices = [
    Device(name: "iPhone 16 Pro Max（5× 长焦）", hasUltraWide: true, hasTelephoto: true,
           switchOvers: [2, 10], expected: ["0.5x", "1x", "2x", "5x"], tele: "5x"),
    Device(name: "iPhone 17 Pro Max（4× 长焦）", hasUltraWide: true, hasTelephoto: true,
           switchOvers: [2, 8], expected: ["0.5x", "1x", "2x", "4x"], tele: "4x"),
    Device(name: "小数长焦（2.5×）", hasUltraWide: true, hasTelephoto: true,
           switchOvers: [2, 5], expected: ["0.5x", "1x", "2x", "2.5x"], tele: "2.5x"),
    Device(name: "无长焦（双广角）", hasUltraWide: true, hasTelephoto: false,
           switchOvers: [2], expected: ["0.5x", "1x", "2x"], tele: nil),
    Device(name: "长焦正好 2×（不重复）", hasUltraWide: true, hasTelephoto: true,
           switchOvers: [2, 4], expected: ["0.5x", "1x", "2x"], tele: "2x"),
]

for device in devices {
    let specs = LensCatalog.plan(hasUltraWide: device.hasUltraWide, hasTelephoto: device.hasTelephoto,
                                 switchOvers: device.switchOvers)
    let ids = specs.map(\.id)
    print("\(device.name): \(ids)")
    check(ids == device.expected, "\(device.name) 目录 \(ids) != \(device.expected)")
    if let tele = device.tele {
        check(specs.contains { $0.id == tele && $0.role == .telephoto }, "\(device.name) 长焦应为 \(tele)")
    } else {
        check(!specs.contains { $0.role == .telephoto }, "\(device.name) 不应有长焦")
    }

    let portrait = LensCandidates.forPortrait(available: ids)
    let landscape = LensCandidates.forLandscape(available: ids)
    check(portrait == ids, "\(device.name) 人像候选应与设备列表一致")
    check(landscape == ids, "\(device.name) 风景候选应与设备列表一致")

    // 提示词中出现的倍率必须恰好是设备列表（当前镜头本身也在列表中）。
    let current = "1x"
    let portraitPrompt = LensPrompt.jsonValue(portrait) + LensPrompt.portraitRule(candidates: portrait, currentLens: current)
    let landscapePrompt = LensPrompt.jsonValue(landscape) + LensPrompt.landscapeRule(candidates: landscape, currentLens: current)
    check(lensTokens(portraitPrompt) == Set(ids), "\(device.name) 人像提示词倍率 \(lensTokens(portraitPrompt)) != \(ids)")
    check(lensTokens(landscapePrompt) == Set(ids), "\(device.name) 风景提示词倍率 \(lensTokens(landscapePrompt)) != \(ids)")

    // 每个设备自己的预设都能通过校验并触发切镜（当前在 1x，手动未干预）。
    for id in ids where id != current {
        check(LensCandidates.decide(recommended: id, candidates: landscape, currentLens: current,
                                    manualSelectionChanged: false) == .autoSwitch(id),
              "\(device.name) 合法焦段 \(id) 应自动切镜")
    }
    // 非法倍率：其他机型的长焦、2.1x、奇怪写法都不切镜。
    for bad in ["2.1x", "3x", "10x", "4.5x", "abc", "", "null"] + ["4x", "5x", "2.5x"].filter({ !ids.contains($0) }) {
        check(LensCandidates.validate(bad, candidates: portrait) == nil, "\(device.name) 人像非法 \(bad) 应被丢弃")
        check(LensCandidates.decide(recommended: bad, candidates: landscape, currentLens: current,
                                    manualSelectionChanged: false) == .keep,
              "\(device.name) 风景非法 \(bad) 不应切镜")
    }
    // 手动选择优先：只提示不切镜。
    if let tele = ids.last, tele != current {
        check(LensCandidates.decide(recommended: tele, candidates: landscape, currentLens: current,
                                    manualSelectionChanged: true) == .suggest(tele),
              "\(device.name) 手动选择后应只提示")
        // 停在两档之间（数码变焦）时也只提示。
        check(LensCandidates.decide(recommended: tele, candidates: landscape, currentLens: nil,
                                    manualSelectionChanged: false) == .suggest(tele),
              "\(device.name) 两档之间应只提示")
    }
    // 返回当前焦段：不动。
    check(LensCandidates.decide(recommended: current, candidates: landscape, currentLens: current,
                                manualSelectionChanged: false) == .keep, "\(device.name) 当前焦段不应切镜")
    // 美食模式仍只在 1x / 2x 中选。
    let food = LensCandidates.forFood(available: ids)
    check(Set(food).isSubset(of: ["1x", "2x"]), "\(device.name) 美食候选 \(food) 超出 1x/2x")
    check(lensTokens(LensPrompt.foodRule(candidates: food, currentLens: current)).isSubset(of: Set(food)),
          "\(device.name) 美食提示词出现候选外倍率")
    if let tele = device.tele, tele != "2x" {
        check(LensCandidates.validate(tele, candidates: food) == nil, "\(device.name) 美食不应切到长焦")
    }
}

// 写法归一与精确匹配（不就近凑）。
let ids17 = ["0.5x", "1x", "2x", "4x"]
check(LensCandidates.validate("4×", candidates: ids17) == "4x", "4× 应归一为 4x")
check(LensCandidates.validate(" 4X ", candidates: ids17) == "4x", "' 4X ' 应归一为 4x")
check(LensCandidates.validate("4", candidates: ids17) == "4x", "4 应归一为 4x")
check(LensCandidates.validate("4.0x", candidates: ids17) == "4x", "4.0x 数值相等应匹配 4x")
check(LensCandidates.validate("5x", candidates: ids17) == nil, "17 Pro Max 上 5x 不应匹配")
check(LensCandidates.validate("3.9x", candidates: ids17) == nil, "3.9x 不应就近匹配 4x")
check(LensCandidates.validate(nil, candidates: ids17) == nil, "nil 应无建议")
let idsDecimal = ["0.5x", "1x", "2x", "2.5x"]
check(LensCandidates.validate("2.50x", candidates: idsDecimal) == "2.5x", "2.50x 应匹配 2.5x")
check(LensCandidates.validate("2.4x", candidates: idsDecimal) == nil, "2.4x 不应匹配 2.5x")

// 空列表：提示词要求 null，任何返回值都不切镜。
let empty: [String] = []
check(LensPrompt.jsonValue(empty) == "null", "空列表 JSON 模板应为 null")
check(lensTokens(LensPrompt.portraitRule(candidates: empty, currentLens: "未知")).isEmpty, "空列表人像提示词不应含倍率")
check(lensTokens(LensPrompt.landscapeRule(candidates: empty, currentLens: "未知")).isEmpty, "空列表风景提示词不应含倍率")
for any in ["1x", "2x", "4x", "5x", "0.5x"] {
    check(LensCandidates.validate(any, candidates: empty) == nil, "空列表下 \(any) 应被丢弃")
    check(LensCandidates.decide(recommended: any, candidates: empty, currentLens: nil,
                                manualSelectionChanged: false) == .keep, "空列表下 \(any) 不应切镜")
}

print("\n通过 \(passes) 项，失败 \(failures) 项")
exit(failures == 0 ? 0 : 1)
