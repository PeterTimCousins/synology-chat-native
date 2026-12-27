// Generated factual protocol identifiers and Unicode mappings from the installed NAS catalogue.
// Source: reference/synology-chat/cache/server-emojione-rulemap.js
// SHA256: 418c399a0dad324d15f44f03430b328f75b56c0be08cf069d9b798df03e8e542
// Native system emoji glyphs are used; no vendor artwork is bundled.
import Foundation

struct ChatReactionKind: Hashable, Identifiable, CaseIterable, RawRepresentable {
    let rawValue: String
    let emoji: String
    let category: String
    let skinTone: Int
    let hasSkinTones: Bool
    var id: String { rawValue }
    var displayName: String {
        if rawValue.hasPrefix("flag_"), let country = Locale(identifier: "en").localizedString(forRegionCode: String(rawValue.dropFirst(5)).uppercased()) {
            return country + " flag"
        }
        let root = rawValue.components(separatedBy: "_tone").first ?? rawValue
        let name = ["thumbsup": "Thumbs up", "thumbsdown": "Thumbs down", "tada": "Celebration"][root]
            ?? root.replacingOccurrences(of: "_", with: " ").capitalized
        let tones = ["", "Light", "Medium light", "Medium", "Medium dark", "Dark"]
        return skinTone > 0 ? name + ", " + tones[skinTone].lowercased() + " skin tone" : name
    }
    init?(rawValue: String) {
        guard let value = Self.byName[rawValue] else { return nil }
        self = value
    }
    private init(_ name: String, _ emoji: String, _ category: String, _ tone: Int, _ root: Bool) {
        rawValue = name; self.emoji = emoji.unicodeScalars.count == 1 ? emoji + "\u{FE0F}" : emoji; self.category = category; skinTone = tone; hasSkinTones = root
    }
    static let categories = ["people", "nature", "food", "activity", "travel", "objects", "symbols", "flags"]
    static let thumbsUp = byName["thumbsup"]!
    static let heart = byName["heart"]!
    static let laughing = byName["laughing"]!
    static let tada = byName["tada"]!
    static let eyes = byName["eyes"]!
    static let smile = byName["smile"]!
    private static let byName = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })
    static func matching(query: String, category: String?, skinTone: Int) -> [Self] {
        let words = query.lowercased().replacingOccurrences(of: ":", with: "").split(whereSeparator: { $0.isWhitespace || $0 == "_" })
        if words.isEmpty, query.contains(where: { !$0.isWhitespace }) { return [] }
        return allCases.filter { value in
            if !words.isEmpty { return words.allSatisfy { value.rawValue.contains($0) || value.displayName.lowercased().contains($0) } }
            return (category == nil || value.category == category) &&
                (value.skinTone == skinTone || (skinTone > 0 && value.skinTone == 0 && !value.hasSkinTones))
        }
    }
    static func inlineSuggestions(_ query: String) -> [Self] {
        let name = query.lowercased()
        guard let first = name.first else { return [] }
        if first.isNumber { return visibleInlineEmoji(named: name).map { [$0] } ?? [] }
        let scored = allCases.enumerated().compactMap { index, kind -> (offset: Int, length: Int, index: Int, kind: Self)? in
            guard kind.category != "flags", let range = kind.rawValue.range(of: name) else { return nil }
            return (kind.rawValue.distance(from: kind.rawValue.startIndex, to: range.lowerBound),
                    kind.rawValue.utf8.count, index, kind)
        }
        // The official list truncates to twenty by match position and short name,
        // then displays that subset by match position and name.
        let visible = scored.sorted {
            if $0.offset != $1.offset { return $0.offset < $1.offset }
            if $0.length != $1.length { return $0.length < $1.length }
            return $0.index > $1.index
        }.prefix(20)
        return visible.sorted {
            $0.offset == $1.offset ? $0.kind.rawValue < $1.kind.rawValue : $0.offset < $1.offset
        }.map(\.kind)
    }
    /// Whether Return takes the first suggestion. ":D", ":o" and "Room:A" are ordinary text, and a name has to begin as typed.
    static func isUnfinishedName(_ query: String, after text: Substring, suggestions: [Self]) -> Bool {
        guard query.count > 1, query == query.lowercased(), text.last.map({ $0.isLetter || $0.isNumber }) != true else { return false }
        return suggestions.first?.rawValue.hasPrefix(query) == true
    }
    static func visibleInlineEmoji(named name: String) -> Self? {
        guard let kind = byName[name.lowercased()], kind.category != "flags" else { return nil }
        return kind
    }
    /// One line each: name, emoji, then its skin tone from 1 to 5, or `*` when it can take one. `#` starts a category.
    /// Kept as text because the same table as code was the largest function of the app.
    static let allCases: [Self] = {
        var category = "", cases: [Self] = []
        cases.reserveCapacity(1800)
        for line in table.utf8.split(separator: UInt8(ascii: "\n")) {
            let parts = line.split(separator: UInt8(ascii: " ")).map { String(Substring($0)) }
            if parts[0] == "#" { category = parts[1]; continue }
            let mark = parts.count > 2 ? parts[2] : ""
            cases.append(.init(parts[0], parts[1], category, Int(mark) ?? 0, mark == "*"))
        }
        return cases
    }()
    private static let table = """
    # people
    grinning 😀
    grimacing 😬
    grin 😁
    joy 😂
    smiley 😃
    smile 😄
    sweat_smile 😅
    laughing 😆
    innocent 😇
    wink 😉
    blush 😊
    slight_smile 🙂
    upside_down 🙃
    relaxed ☺
    yum 😋
    relieved 😌
    heart_eyes 😍
    kissing_heart 😘
    kissing 😗
    kissing_smiling_eyes 😙
    kissing_closed_eyes 😚
    stuck_out_tongue_winking_eye 😜
    stuck_out_tongue_closed_eyes 😝
    stuck_out_tongue 😛
    money_mouth 🤑
    nerd 🤓
    sunglasses 😎
    hugging 🤗
    smirk 😏
    no_mouth 😶
    neutral_face 😐
    expressionless 😑
    unamused 😒
    rolling_eyes 🙄
    thinking 🤔
    flushed 😳
    disappointed 😞
    worried 😟
    angry 😠
    rage 😡
    pensive 😔
    confused 😕
    slight_frown 🙁
    frowning2 ☹
    persevere 😣
    confounded 😖
    tired_face 😫
    weary 😩
    triumph 😤
    open_mouth 😮
    scream 😱
    fearful 😨
    cold_sweat 😰
    hushed 😯
    frowning 😦
    anguished 😧
    cry 😢
    disappointed_relieved 😥
    sleepy 😪
    sweat 😓
    sob 😭
    dizzy_face 😵
    astonished 😲
    zipper_mouth 🤐
    mask 😷
    thermometer_face 🤒
    head_bandage 🤕
    sleeping 😴
    zzz 💤
    poop 💩
    smiling_imp 😈
    imp 👿
    japanese_ogre 👹
    japanese_goblin 👺
    skull 💀
    ghost 👻
    alien 👽
    robot 🤖
    smiley_cat 😺
    smile_cat 😸
    joy_cat 😹
    heart_eyes_cat 😻
    smirk_cat 😼
    kissing_cat 😽
    scream_cat 🙀
    crying_cat_face 😿
    pouting_cat 😾
    raised_hands 🙌 *
    clap 👏 *
    wave 👋 *
    thumbsup 👍 *
    thumbsdown 👎 *
    punch 👊 *
    fist ✊ *
    v ✌ *
    ok_hand 👌 *
    raised_hand ✋ *
    open_hands 👐 *
    muscle 💪 *
    pray 🙏 *
    point_up ☝ *
    point_up_2 👆 *
    point_down 👇 *
    point_left 👈 *
    point_right 👉 *
    middle_finger 🖕 *
    hand_splayed 🖐 *
    metal 🤘 *
    vulcan 🖖 *
    writing_hand ✍ *
    nail_care 💅 *
    lips 👄
    tongue 👅
    ear 👂 *
    nose 👃 *
    eye 👁
    eyes 👀
    bust_in_silhouette 👤
    busts_in_silhouette 👥
    speaking_head 🗣
    baby 👶 *
    boy 👦 *
    girl 👧 *
    man 👨 *
    woman 👩 *
    person_with_blond_hair 👱 *
    older_man 👴 *
    older_woman 👵 *
    man_with_gua_pi_mao 👲 *
    man_with_turban 👳 *
    cop 👮 *
    construction_worker 👷 *
    guardsman 💂 *
    spy 🕵 *
    santa 🎅 *
    angel 👼 *
    princess 👸 *
    bride_with_veil 👰 *
    walking 🚶 *
    runner 🏃 *
    dancer 💃 *
    dancers 👯
    couple 👫
    two_men_holding_hands 👬
    two_women_holding_hands 👭
    bow 🙇 *
    information_desk_person 💁 *
    no_good 🙅 *
    ok_woman 🙆 *
    raising_hand 🙋 *
    person_with_pouting_face 🙎 *
    person_frowning 🙍 *
    haircut 💇 *
    massage 💆 *
    couple_with_heart 💑
    couple_ww 👩❤👩
    couple_mm 👨❤👨
    couplekiss 💏
    kiss_ww 👩❤💋👩
    kiss_mm 👨❤💋👨
    family 👪
    family_mwg 👨👩👧
    family_mwgb 👨👩👧👦
    family_mwbb 👨👩👦👦
    family_mwgg 👨👩👧👧
    family_wwb 👩👩👦
    family_wwg 👩👩👧
    family_wwgb 👩👩👧👦
    family_wwbb 👩👩👦👦
    family_wwgg 👩👩👧👧
    family_mmb 👨👨👦
    family_mmg 👨👨👧
    family_mmgb 👨👨👧👦
    family_mmbb 👨👨👦👦
    family_mmgg 👨👨👧👧
    womans_clothes 👚
    shirt 👕
    jeans 👖
    necktie 👔
    dress 👗
    bikini 👙
    kimono 👘
    lipstick 💄
    kiss 💋
    footprints 👣
    high_heel 👠
    sandal 👡
    boot 👢
    mans_shoe 👞
    athletic_shoe 👟
    womans_hat 👒
    tophat 🎩
    helmet_with_cross ⛑
    mortar_board 🎓
    crown 👑
    school_satchel 🎒
    pouch 👝
    purse 👛
    handbag 👜
    briefcase 💼
    eyeglasses 👓
    dark_sunglasses 🕶
    ring 💍
    closed_umbrella 🌂
    raised_hands_tone1 🙌🏻 1
    raised_hands_tone2 🙌🏼 2
    raised_hands_tone3 🙌🏽 3
    raised_hands_tone4 🙌🏾 4
    raised_hands_tone5 🙌🏿 5
    clap_tone1 👏🏻 1
    clap_tone2 👏🏼 2
    clap_tone3 👏🏽 3
    clap_tone4 👏🏾 4
    clap_tone5 👏🏿 5
    wave_tone1 👋🏻 1
    wave_tone2 👋🏼 2
    wave_tone3 👋🏽 3
    wave_tone4 👋🏾 4
    wave_tone5 👋🏿 5
    thumbsup_tone1 👍🏻 1
    thumbsup_tone2 👍🏼 2
    thumbsup_tone3 👍🏽 3
    thumbsup_tone4 👍🏾 4
    thumbsup_tone5 👍🏿 5
    thumbsdown_tone1 👎🏻 1
    thumbsdown_tone2 👎🏼 2
    thumbsdown_tone3 👎🏽 3
    thumbsdown_tone4 👎🏾 4
    thumbsdown_tone5 👎🏿 5
    punch_tone1 👊🏻 1
    punch_tone2 👊🏼 2
    punch_tone3 👊🏽 3
    punch_tone4 👊🏾 4
    punch_tone5 👊🏿 5
    fist_tone1 ✊🏻 1
    fist_tone2 ✊🏼 2
    fist_tone3 ✊🏽 3
    fist_tone4 ✊🏾 4
    fist_tone5 ✊🏿 5
    v_tone1 ✌🏻 1
    v_tone2 ✌🏼 2
    v_tone3 ✌🏽 3
    v_tone4 ✌🏾 4
    v_tone5 ✌🏿 5
    ok_hand_tone1 👌🏻 1
    ok_hand_tone2 👌🏼 2
    ok_hand_tone3 👌🏽 3
    ok_hand_tone4 👌🏾 4
    ok_hand_tone5 👌🏿 5
    raised_hand_tone1 ✋🏻 1
    raised_hand_tone2 ✋🏼 2
    raised_hand_tone3 ✋🏽 3
    raised_hand_tone4 ✋🏾 4
    raised_hand_tone5 ✋🏿 5
    open_hands_tone1 👐🏻 1
    open_hands_tone2 👐🏼 2
    open_hands_tone3 👐🏽 3
    open_hands_tone4 👐🏾 4
    open_hands_tone5 👐🏿 5
    muscle_tone1 💪🏻 1
    muscle_tone2 💪🏼 2
    muscle_tone3 💪🏽 3
    muscle_tone4 💪🏾 4
    muscle_tone5 💪🏿 5
    pray_tone1 🙏🏻 1
    pray_tone2 🙏🏼 2
    pray_tone3 🙏🏽 3
    pray_tone4 🙏🏾 4
    pray_tone5 🙏🏿 5
    point_up_tone1 ☝🏻 1
    point_up_tone2 ☝🏼 2
    point_up_tone3 ☝🏽 3
    point_up_tone4 ☝🏾 4
    point_up_tone5 ☝🏿 5
    point_up_2_tone1 👆🏻 1
    point_up_2_tone2 👆🏼 2
    point_up_2_tone3 👆🏽 3
    point_up_2_tone4 👆🏾 4
    point_up_2_tone5 👆🏿 5
    point_down_tone1 👇🏻 1
    point_down_tone2 👇🏼 2
    point_down_tone3 👇🏽 3
    point_down_tone4 👇🏾 4
    point_down_tone5 👇🏿 5
    point_left_tone1 👈🏻 1
    point_left_tone2 👈🏼 2
    point_left_tone3 👈🏽 3
    point_left_tone4 👈🏾 4
    point_left_tone5 👈🏿 5
    point_right_tone1 👉🏻 1
    point_right_tone2 👉🏼 2
    point_right_tone3 👉🏽 3
    point_right_tone4 👉🏾 4
    point_right_tone5 👉🏿 5
    middle_finger_tone1 🖕🏻 1
    middle_finger_tone2 🖕🏼 2
    middle_finger_tone3 🖕🏽 3
    middle_finger_tone4 🖕🏾 4
    middle_finger_tone5 🖕🏿 5
    hand_splayed_tone1 🖐🏻 1
    hand_splayed_tone2 🖐🏼 2
    hand_splayed_tone3 🖐🏽 3
    hand_splayed_tone4 🖐🏾 4
    hand_splayed_tone5 🖐🏿 5
    metal_tone1 🤘🏻 1
    metal_tone2 🤘🏼 2
    metal_tone3 🤘🏽 3
    metal_tone4 🤘🏾 4
    metal_tone5 🤘🏿 5
    vulcan_tone1 🖖🏻 1
    vulcan_tone2 🖖🏼 2
    vulcan_tone3 🖖🏽 3
    vulcan_tone4 🖖🏾 4
    vulcan_tone5 🖖🏿 5
    writing_hand_tone1 ✍🏻 1
    writing_hand_tone2 ✍🏼 2
    writing_hand_tone3 ✍🏽 3
    writing_hand_tone4 ✍🏾 4
    writing_hand_tone5 ✍🏿 5
    nail_care_tone1 💅🏻 1
    nail_care_tone2 💅🏼 2
    nail_care_tone3 💅🏽 3
    nail_care_tone4 💅🏾 4
    nail_care_tone5 💅🏿 5
    ear_tone1 👂🏻 1
    ear_tone2 👂🏼 2
    ear_tone3 👂🏽 3
    ear_tone4 👂🏾 4
    ear_tone5 👂🏿 5
    nose_tone1 👃🏻 1
    nose_tone2 👃🏼 2
    nose_tone3 👃🏽 3
    nose_tone4 👃🏾 4
    nose_tone5 👃🏿 5
    baby_tone1 👶🏻 1
    baby_tone2 👶🏼 2
    baby_tone3 👶🏽 3
    baby_tone4 👶🏾 4
    baby_tone5 👶🏿 5
    boy_tone1 👦🏻 1
    boy_tone2 👦🏼 2
    boy_tone3 👦🏽 3
    boy_tone4 👦🏾 4
    boy_tone5 👦🏿 5
    girl_tone1 👧🏻 1
    girl_tone2 👧🏼 2
    girl_tone3 👧🏽 3
    girl_tone4 👧🏾 4
    girl_tone5 👧🏿 5
    man_tone1 👨🏻 1
    man_tone2 👨🏼 2
    man_tone3 👨🏽 3
    man_tone4 👨🏾 4
    man_tone5 👨🏿 5
    woman_tone1 👩🏻 1
    woman_tone2 👩🏼 2
    woman_tone3 👩🏽 3
    woman_tone4 👩🏾 4
    woman_tone5 👩🏿 5
    person_with_blond_hair_tone1 👱🏻 1
    person_with_blond_hair_tone2 👱🏼 2
    person_with_blond_hair_tone3 👱🏽 3
    person_with_blond_hair_tone4 👱🏾 4
    person_with_blond_hair_tone5 👱🏿 5
    older_man_tone1 👴🏻 1
    older_man_tone2 👴🏼 2
    older_man_tone3 👴🏽 3
    older_man_tone4 👴🏾 4
    older_man_tone5 👴🏿 5
    older_woman_tone1 👵🏻 1
    older_woman_tone2 👵🏼 2
    older_woman_tone3 👵🏽 3
    older_woman_tone4 👵🏾 4
    older_woman_tone5 👵🏿 5
    man_with_gua_pi_mao_tone1 👲🏻 1
    man_with_gua_pi_mao_tone2 👲🏼 2
    man_with_gua_pi_mao_tone3 👲🏽 3
    man_with_gua_pi_mao_tone4 👲🏾 4
    man_with_gua_pi_mao_tone5 👲🏿 5
    man_with_turban_tone1 👳🏻 1
    man_with_turban_tone2 👳🏼 2
    man_with_turban_tone3 👳🏽 3
    man_with_turban_tone4 👳🏾 4
    man_with_turban_tone5 👳🏿 5
    cop_tone1 👮🏻 1
    cop_tone2 👮🏼 2
    cop_tone3 👮🏽 3
    cop_tone4 👮🏾 4
    cop_tone5 👮🏿 5
    construction_worker_tone1 👷🏻 1
    construction_worker_tone2 👷🏼 2
    construction_worker_tone3 👷🏽 3
    construction_worker_tone4 👷🏾 4
    construction_worker_tone5 👷🏿 5
    guardsman_tone1 💂🏻 1
    guardsman_tone2 💂🏼 2
    guardsman_tone3 💂🏽 3
    guardsman_tone4 💂🏾 4
    guardsman_tone5 💂🏿 5
    santa_tone1 🎅🏻 1
    santa_tone2 🎅🏼 2
    santa_tone3 🎅🏽 3
    santa_tone4 🎅🏾 4
    santa_tone5 🎅🏿 5
    angel_tone1 👼🏻 1
    angel_tone2 👼🏼 2
    angel_tone3 👼🏽 3
    angel_tone4 👼🏾 4
    angel_tone5 👼🏿 5
    princess_tone1 👸🏻 1
    princess_tone2 👸🏼 2
    princess_tone3 👸🏽 3
    princess_tone4 👸🏾 4
    princess_tone5 👸🏿 5
    bride_with_veil_tone1 👰🏻 1
    bride_with_veil_tone2 👰🏼 2
    bride_with_veil_tone3 👰🏽 3
    bride_with_veil_tone4 👰🏾 4
    bride_with_veil_tone5 👰🏿 5
    walking_tone1 🚶🏻 1
    walking_tone2 🚶🏼 2
    walking_tone3 🚶🏽 3
    walking_tone4 🚶🏾 4
    walking_tone5 🚶🏿 5
    runner_tone1 🏃🏻 1
    runner_tone2 🏃🏼 2
    runner_tone3 🏃🏽 3
    runner_tone4 🏃🏾 4
    runner_tone5 🏃🏿 5
    dancer_tone1 💃🏻 1
    dancer_tone2 💃🏼 2
    dancer_tone3 💃🏽 3
    dancer_tone4 💃🏾 4
    dancer_tone5 💃🏿 5
    bow_tone1 🙇🏻 1
    bow_tone2 🙇🏼 2
    bow_tone3 🙇🏽 3
    bow_tone4 🙇🏾 4
    bow_tone5 🙇🏿 5
    information_desk_person_tone1 💁🏻 1
    information_desk_person_tone2 💁🏼 2
    information_desk_person_tone3 💁🏽 3
    information_desk_person_tone4 💁🏾 4
    information_desk_person_tone5 💁🏿 5
    no_good_tone1 🙅🏻 1
    no_good_tone2 🙅🏼 2
    no_good_tone3 🙅🏽 3
    no_good_tone4 🙅🏾 4
    no_good_tone5 🙅🏿 5
    ok_woman_tone1 🙆🏻 1
    ok_woman_tone2 🙆🏼 2
    ok_woman_tone3 🙆🏽 3
    ok_woman_tone4 🙆🏾 4
    ok_woman_tone5 🙆🏿 5
    raising_hand_tone1 🙋🏻 1
    raising_hand_tone2 🙋🏼 2
    raising_hand_tone3 🙋🏽 3
    raising_hand_tone4 🙋🏾 4
    raising_hand_tone5 🙋🏿 5
    person_with_pouting_face_tone1 🙎🏻 1
    person_with_pouting_face_tone2 🙎🏼 2
    person_with_pouting_face_tone3 🙎🏽 3
    person_with_pouting_face_tone4 🙎🏾 4
    person_with_pouting_face_tone5 🙎🏿 5
    person_frowning_tone1 🙍🏻 1
    person_frowning_tone2 🙍🏼 2
    person_frowning_tone3 🙍🏽 3
    person_frowning_tone5 🙍🏿 5
    haircut_tone1 💇🏻 1
    haircut_tone2 💇🏼 2
    haircut_tone3 💇🏽 3
    haircut_tone4 💇🏾 4
    haircut_tone5 💇🏿 5
    massage_tone1 💆🏻 1
    massage_tone2 💆🏼 2
    massage_tone3 💆🏽 3
    massage_tone4 💆🏾 4
    massage_tone5 💆🏿 5
    spy_tone1 🕵🏻 1
    spy_tone2 🕵🏼 2
    spy_tone3 🕵🏽 3
    spy_tone4 🕵🏾 4
    spy_tone5 🕵🏿 5
    prince_tone1 🤴🏻 1
    prince_tone2 🤴🏼 2
    prince_tone3 🤴🏽 3
    prince_tone4 🤴🏾 4
    prince_tone5 🤴🏿 5
    mrs_claus_tone1 🤶🏻 1
    mrs_claus_tone2 🤶🏼 2
    mrs_claus_tone3 🤶🏽 3
    mrs_claus_tone4 🤶🏾 4
    mrs_claus_tone5 🤶🏿 5
    man_in_tuxedo_tone1 🤵🏻 1
    man_in_tuxedo_tone2 🤵🏼 2
    man_in_tuxedo_tone3 🤵🏽 3
    man_in_tuxedo_tone4 🤵🏾 4
    man_in_tuxedo_tone5 🤵🏿 5
    shrug_tone1 🤷🏻 1
    shrug_tone2 🤷🏼 2
    shrug_tone3 🤷🏽 3
    shrug_tone4 🤷🏾 4
    shrug_tone5 🤷🏿 5
    face_palm_tone1 🤦🏻 1
    face_palm_tone2 🤦🏼 2
    face_palm_tone3 🤦🏽 3
    face_palm_tone4 🤦🏾 4
    face_palm_tone5 🤦🏿 5
    pregnant_woman_tone1 🤰🏻 1
    pregnant_woman_tone2 🤰🏼 2
    pregnant_woman_tone3 🤰🏽 3
    pregnant_woman_tone4 🤰🏾 4
    pregnant_woman_tone5 🤰🏿 5
    selfie_tone1 🤳🏻 1
    selfie_tone2 🤳🏼 2
    selfie_tone3 🤳🏽 3
    selfie_tone4 🤳🏾 4
    selfie_tone5 🤳🏿 5
    fingers_crossed_tone1 🤞🏻 1
    fingers_crossed_tone2 🤞🏼 2
    fingers_crossed_tone3 🤞🏽 3
    fingers_crossed_tone4 🤞🏾 4
    fingers_crossed_tone5 🤞🏿 5
    call_me_tone1 🤙🏻 1
    call_me_tone2 🤙🏼 2
    call_me_tone3 🤙🏽 3
    call_me_tone4 🤙🏾 4
    call_me_tone5 🤙🏿 5
    left_facing_fist_tone1 🤛🏻 1
    left_facing_fist_tone2 🤛🏼 2
    left_facing_fist_tone3 🤛🏽 3
    left_facing_fist_tone4 🤛🏾 4
    left_facing_fist_tone5 🤛🏿 5
    right_facing_fist_tone1 🤜🏻 1
    right_facing_fist_tone2 🤜🏼 2
    right_facing_fist_tone3 🤜🏽 3
    right_facing_fist_tone4 🤜🏾 4
    right_facing_fist_tone5 🤜🏿 5
    raised_back_of_hand_tone1 🤚🏻 1
    raised_back_of_hand_tone2 🤚🏼 2
    raised_back_of_hand_tone3 🤚🏽 3
    raised_back_of_hand_tone4 🤚🏾 4
    raised_back_of_hand_tone5 🤚🏿 5
    handshake_tone1 🤝🏻 1
    handshake_tone2 🤝🏼 2
    handshake_tone3 🤝🏽 3
    handshake_tone4 🤝🏾 4
    handshake_tone5 🤝🏿 5
    cowboy 🤠
    clown 🤡
    nauseated_face 🤢
    rofl 🤣
    drooling_face 🤤
    lying_face 🤥
    sneezing_face 🤧
    prince 🤴 *
    man_in_tuxedo 🤵 *
    mrs_claus 🤶 *
    face_palm 🤦 *
    shrug 🤷 *
    pregnant_woman 🤰 *
    selfie 🤳 *
    man_dancing 🕺 *
    call_me 🤙 *
    raised_back_of_hand 🤚 *
    left_facing_fist 🤛 *
    right_facing_fist 🤜 *
    handshake 🤝 *
    fingers_crossed 🤞 *
    # nature
    dog 🐶
    cat 🐱
    mouse 🐭
    hamster 🐹
    rabbit 🐰
    bear 🐻
    panda_face 🐼
    koala 🐨
    tiger 🐯
    lion_face 🦁
    cow 🐮
    pig 🐷
    pig_nose 🐽
    frog 🐸
    octopus 🐙
    monkey_face 🐵
    see_no_evil 🙈
    hear_no_evil 🙉
    speak_no_evil 🙊
    monkey 🐒
    chicken 🐔
    penguin 🐧
    bird 🐦
    baby_chick 🐤
    hatching_chick 🐣
    hatched_chick 🐥
    wolf 🐺
    boar 🐗
    horse 🐴
    unicorn 🦄
    bee 🐝
    bug 🐛
    snail 🐌
    beetle 🐞
    ant 🐜
    spider 🕷
    scorpion 🦂
    crab 🦀
    snake 🐍
    turtle 🐢
    tropical_fish 🐠
    fish 🐟
    blowfish 🐡
    dolphin 🐬
    whale 🐳
    whale2 🐋
    crocodile 🐊
    leopard 🐆
    tiger2 🐅
    water_buffalo 🐃
    ox 🐂
    cow2 🐄
    dromedary_camel 🐪
    camel 🐫
    elephant 🐘
    goat 🐐
    ram 🐏
    sheep 🐑
    racehorse 🐎
    pig2 🐖
    rat 🐀
    mouse2 🐁
    rooster 🐓
    turkey 🦃
    dove 🕊
    dog2 🐕
    poodle 🐩
    cat2 🐈
    rabbit2 🐇
    chipmunk 🐿
    feet 🐾
    dragon 🐉
    dragon_face 🐲
    cactus 🌵
    christmas_tree 🎄
    evergreen_tree 🌲
    deciduous_tree 🌳
    palm_tree 🌴
    seedling 🌱
    herb 🌿
    shamrock ☘
    four_leaf_clover 🍀
    bamboo 🎍
    tanabata_tree 🎋
    leaves 🍃
    fallen_leaf 🍂
    maple_leaf 🍁
    ear_of_rice 🌾
    hibiscus 🌺
    sunflower 🌻
    rose 🌹
    tulip 🌷
    blossom 🌼
    cherry_blossom 🌸
    bouquet 💐
    mushroom 🍄
    chestnut 🌰
    jack_o_lantern 🎃
    shell 🐚
    spider_web 🕸
    earth_americas 🌎
    earth_africa 🌍
    earth_asia 🌏
    full_moon 🌕
    waning_gibbous_moon 🌖
    last_quarter_moon 🌗
    waning_crescent_moon 🌘
    new_moon 🌑
    waxing_crescent_moon 🌒
    first_quarter_moon 🌓
    waxing_gibbous_moon 🌔
    new_moon_with_face 🌚
    full_moon_with_face 🌝
    first_quarter_moon_with_face 🌛
    last_quarter_moon_with_face 🌜
    sun_with_face 🌞
    crescent_moon 🌙
    star ⭐
    star2 🌟
    dizzy 💫
    sparkles ✨
    comet ☄
    sunny ☀
    white_sun_small_cloud 🌤
    partly_sunny ⛅
    white_sun_cloud 🌥
    white_sun_rain_cloud 🌦
    cloud ☁
    cloud_rain 🌧
    thunder_cloud_rain ⛈
    cloud_lightning 🌩
    zap ⚡
    fire 🔥
    boom 💥
    snowflake ❄
    cloud_snow 🌨
    snowman2 ☃
    snowman ⛄
    wind_blowing_face 🌬
    dash 💨
    cloud_tornado 🌪
    fog 🌫
    umbrella2 ☂
    umbrella ☔
    droplet 💧
    sweat_drops 💦
    ocean 🌊
    eagle 🦅
    duck 🦆
    bat 🦇
    shark 🦈
    owl 🦉
    fox 🦊
    butterfly 🦋
    deer 🦌
    gorilla 🦍
    lizard 🦎
    rhino 🦏
    wilted_rose 🥀
    shrimp 🦐
    squid 🦑
    # food
    green_apple 🍏
    apple 🍎
    pear 🍐
    tangerine 🍊
    lemon 🍋
    banana 🍌
    watermelon 🍉
    grapes 🍇
    strawberry 🍓
    melon 🍈
    cherries 🍒
    peach 🍑
    pineapple 🍍
    tomato 🍅
    eggplant 🍆
    hot_pepper 🌶
    corn 🌽
    sweet_potato 🍠
    honey_pot 🍯
    bread 🍞
    cheese 🧀
    poultry_leg 🍗
    meat_on_bone 🍖
    fried_shrimp 🍤
    cooking 🍳
    hamburger 🍔
    fries 🍟
    hotdog 🌭
    pizza 🍕
    spaghetti 🍝
    taco 🌮
    burrito 🌯
    ramen 🍜
    stew 🍲
    fish_cake 🍥
    sushi 🍣
    bento 🍱
    curry 🍛
    rice_ball 🍙
    rice 🍚
    rice_cracker 🍘
    oden 🍢
    dango 🍡
    shaved_ice 🍧
    ice_cream 🍨
    icecream 🍦
    cake 🍰
    birthday 🎂
    custard 🍮
    candy 🍬
    lollipop 🍭
    chocolate_bar 🍫
    popcorn 🍿
    doughnut 🍩
    cookie 🍪
    beer 🍺
    beers 🍻
    wine_glass 🍷
    cocktail 🍸
    tropical_drink 🍹
    champagne 🍾
    sake 🍶
    tea 🍵
    coffee ☕
    baby_bottle 🍼
    fork_and_knife 🍴
    fork_knife_plate 🍽
    croissant 🥐
    avocado 🥑
    cucumber 🥒
    bacon 🥓
    potato 🥔
    carrot 🥕
    french_bread 🥖
    salad 🥗
    shallow_pan_of_food 🥘
    stuffed_flatbread 🥙
    champagne_glass 🥂
    tumbler_glass 🥃
    spoon 🥄
    egg 🥚
    milk 🥛
    peanuts 🥜
    kiwi 🥝
    pancakes 🥞
    # activity
    soccer ⚽
    basketball 🏀
    football 🏈
    baseball ⚾
    tennis 🎾
    volleyball 🏐
    rugby_football 🏉
    8ball 🎱
    golf ⛳
    golfer 🏌
    ping_pong 🏓
    badminton 🏸
    hockey 🏒
    field_hockey 🏑
    cricket 🏏
    ski 🎿
    skier ⛷
    snowboarder 🏂
    ice_skate ⛸
    bow_and_arrow 🏹
    fishing_pole_and_fish 🎣
    rowboat 🚣 *
    swimmer 🏊 *
    surfer 🏄 *
    bath 🛀 *
    basketball_player ⛹ *
    lifter 🏋 *
    bicyclist 🚴 *
    mountain_bicyclist 🚵 *
    horse_racing 🏇 *
    levitate 🕴
    trophy 🏆
    running_shirt_with_sash 🎽
    medal 🏅
    military_medal 🎖
    reminder_ribbon 🎗
    rosette 🏵
    ticket 🎫
    tickets 🎟
    performing_arts 🎭
    art 🎨
    circus_tent 🎪
    microphone 🎤
    headphones 🎧
    musical_score 🎼
    musical_keyboard 🎹
    saxophone 🎷
    trumpet 🎺
    guitar 🎸
    violin 🎻
    clapper 🎬
    video_game 🎮
    space_invader 👾
    dart 🎯
    game_die 🎲
    slot_machine 🎰
    bowling 🎳
    rowboat_tone1 🚣🏻 1
    rowboat_tone2 🚣🏼 2
    rowboat_tone3 🚣🏽 3
    rowboat_tone4 🚣🏾 4
    rowboat_tone5 🚣🏿 5
    swimmer_tone1 🏊🏻 1
    swimmer_tone2 🏊🏼 2
    swimmer_tone3 🏊🏽 3
    swimmer_tone4 🏊🏾 4
    swimmer_tone5 🏊🏿 5
    surfer_tone1 🏄🏻 1
    surfer_tone2 🏄🏼 2
    surfer_tone3 🏄🏽 3
    surfer_tone4 🏄🏾 4
    surfer_tone5 🏄🏿 5
    bath_tone1 🛀🏻 1
    bath_tone2 🛀🏼 2
    bath_tone3 🛀🏽 3
    bath_tone4 🛀🏾 4
    bath_tone5 🛀🏿 5
    basketball_player_tone1 ⛹🏻 1
    basketball_player_tone2 ⛹🏼 2
    basketball_player_tone3 ⛹🏽 3
    basketball_player_tone4 ⛹🏾 4
    basketball_player_tone5 ⛹🏿 5
    lifter_tone1 🏋🏻 1
    lifter_tone2 🏋🏼 2
    lifter_tone3 🏋🏽 3
    lifter_tone4 🏋🏾 4
    lifter_tone5 🏋🏿 5
    bicyclist_tone1 🚴🏻 1
    bicyclist_tone2 🚴🏼 2
    bicyclist_tone3 🚴🏽 3
    bicyclist_tone4 🚴🏾 4
    bicyclist_tone5 🚴🏿 5
    mountain_bicyclist_tone1 🚵🏻 1
    mountain_bicyclist_tone2 🚵🏼 2
    mountain_bicyclist_tone3 🚵🏽 3
    mountain_bicyclist_tone4 🚵🏾 4
    mountain_bicyclist_tone5 🚵🏿 5
    horse_racing_tone1 🏇🏻 1
    horse_racing_tone2 🏇🏼 2
    horse_racing_tone3 🏇🏽 3
    horse_racing_tone4 🏇🏾 4
    horse_racing_tone5 🏇🏿 5
    man_dancing_tone1 🕺🏻 1
    man_dancing_tone2 🕺🏼 2
    man_dancing_tone3 🕺🏽 3
    man_dancing_tone4 🕺🏾 4
    man_dancing_tone5 🕺🏿 5
    cartwheel_tone1 🤸🏻 1
    cartwheel_tone2 🤸🏼 2
    cartwheel_tone3 🤸🏽 3
    cartwheel_tone4 🤸🏾 4
    cartwheel_tone5 🤸🏿 5
    wrestlers_tone1 🤼🏻 1
    wrestlers_tone2 🤼🏼 2
    wrestlers_tone3 🤼🏽 3
    wrestlers_tone4 🤼🏾 4
    wrestlers_tone5 🤼🏿 5
    water_polo_tone1 🤽🏻 1
    water_polo_tone2 🤽🏼 2
    water_polo_tone3 🤽🏽 3
    water_polo_tone4 🤽🏾 4
    water_polo_tone5 🤽🏿 5
    handball_tone1 🤾🏻 1
    handball_tone2 🤾🏼 2
    handball_tone3 🤾🏽 3
    handball_tone4 🤾🏾 4
    handball_tone5 🤾🏿 5
    juggling_tone1 🤹🏻 1
    juggling_tone2 🤹🏼 2
    juggling_tone3 🤹🏽 3
    juggling_tone4 🤹🏾 4
    juggling_tone5 🤹🏿 5
    cartwheel 🤸 *
    juggling 🤹 *
    wrestlers 🤼 *
    boxing_glove 🥊
    martial_arts_uniform 🥋
    water_polo 🤽 *
    handball 🤾 *
    goal 🥅
    fencer 🤺
    first_place 🥇
    third_place 🥉
    drum 🥁
    # travel
    red_car 🚗
    taxi 🚕
    blue_car 🚙
    bus 🚌
    trolleybus 🚎
    race_car 🏎
    police_car 🚓
    ambulance 🚑
    fire_engine 🚒
    minibus 🚐
    truck 🚚
    articulated_lorry 🚛
    tractor 🚜
    motorcycle 🏍
    bike 🚲
    rotating_light 🚨
    oncoming_police_car 🚔
    oncoming_bus 🚍
    oncoming_automobile 🚘
    oncoming_taxi 🚖
    aerial_tramway 🚡
    mountain_cableway 🚠
    suspension_railway 🚟
    railway_car 🚃
    train 🚋
    monorail 🚝
    bullettrain_side 🚄
    bullettrain_front 🚅
    light_rail 🚈
    mountain_railway 🚞
    steam_locomotive 🚂
    train2 🚆
    metro 🚇
    tram 🚊
    station 🚉
    helicopter 🚁
    airplane_small 🛩
    airplane ✈
    airplane_departure 🛫
    airplane_arriving 🛬
    sailboat ⛵
    motorboat 🛥
    speedboat 🚤
    ferry ⛴
    cruise_ship 🛳
    rocket 🚀
    satellite_orbital 🛰
    seat 💺
    anchor ⚓
    construction 🚧
    fuelpump ⛽
    busstop 🚏
    vertical_traffic_light 🚦
    traffic_light 🚥
    checkered_flag 🏁
    ship 🚢
    ferris_wheel 🎡
    roller_coaster 🎢
    carousel_horse 🎠
    construction_site 🏗
    foggy 🌁
    tokyo_tower 🗼
    factory 🏭
    fountain ⛲
    rice_scene 🎑
    mountain ⛰
    mountain_snow 🏔
    mount_fuji 🗻
    volcano 🌋
    japan 🗾
    camping 🏕
    tent ⛺
    park 🏞
    motorway 🛣
    railway_track 🛤
    sunrise 🌅
    sunrise_over_mountains 🌄
    desert 🏜
    beach 🏖
    island 🏝
    city_sunset 🌇
    city_dusk 🌆
    cityscape 🏙
    night_with_stars 🌃
    bridge_at_night 🌉
    milky_way 🌌
    stars 🌠
    sparkler 🎇
    fireworks 🎆
    rainbow 🌈
    homes 🏘
    european_castle 🏰
    japanese_castle 🏯
    stadium 🏟
    statue_of_liberty 🗽
    house 🏠
    house_with_garden 🏡
    house_abandoned 🏚
    office 🏢
    department_store 🏬
    post_office 🏣
    european_post_office 🏤
    hospital 🏥
    bank 🏦
    hotel 🏨
    convenience_store 🏪
    school 🏫
    love_hotel 🏩
    wedding 💒
    classical_building 🏛
    church ⛪
    mosque 🕌
    synagogue 🕍
    kaaba 🕋
    shinto_shrine ⛩
    scooter 🛴
    motor_scooter 🛵
    canoe 🛶
    # objects
    watch ⌚
    iphone 📱
    calling 📲
    computer 💻
    keyboard ⌨
    desktop 🖥
    printer 🖨
    mouse_three_button 🖱
    trackball 🖲
    joystick 🕹
    compression 🗜
    minidisc 💽
    floppy_disk 💾
    cd 💿
    dvd 📀
    vhs 📼
    camera 📷
    camera_with_flash 📸
    video_camera 📹
    movie_camera 🎥
    projector 📽
    film_frames 🎞
    telephone_receiver 📞
    telephone ☎
    pager 📟
    fax 📠
    tv 📺
    radio 📻
    microphone2 🎙
    level_slider 🎚
    control_knobs 🎛
    stopwatch ⏱
    timer ⏲
    alarm_clock ⏰
    clock 🕰
    hourglass_flowing_sand ⏳
    hourglass ⌛
    satellite 📡
    battery 🔋
    electric_plug 🔌
    bulb 💡
    flashlight 🔦
    candle 🕯
    wastebasket 🗑
    oil 🛢
    money_with_wings 💸
    dollar 💵
    yen 💴
    euro 💶
    pound 💷
    moneybag 💰
    credit_card 💳
    gem 💎
    scales ⚖
    wrench 🔧
    hammer 🔨
    hammer_pick ⚒
    tools 🛠
    pick ⛏
    nut_and_bolt 🔩
    gear ⚙
    chains ⛓
    gun 🔫
    bomb 💣
    knife 🔪
    dagger 🗡
    crossed_swords ⚔
    shield 🛡
    smoking 🚬
    skull_crossbones ☠
    coffin ⚰
    urn ⚱
    amphora 🏺
    crystal_ball 🔮
    prayer_beads 📿
    barber 💈
    alembic ⚗
    telescope 🔭
    microscope 🔬
    hole 🕳
    pill 💊
    syringe 💉
    thermometer 🌡
    label 🏷
    bookmark 🔖
    toilet 🚽
    shower 🚿
    bathtub 🛁
    key 🔑
    key2 🗝
    couch 🛋
    sleeping_accommodation 🛌
    bed 🛏
    door 🚪
    bellhop 🛎
    frame_photo 🖼
    map 🗺
    beach_umbrella ⛱
    moyai 🗿
    shopping_bags 🛍
    balloon 🎈
    flags 🎏
    ribbon 🎀
    gift 🎁
    confetti_ball 🎊
    tada 🎉
    dolls 🎎
    wind_chime 🎐
    crossed_flags 🎌
    izakaya_lantern 🏮
    envelope ✉
    envelope_with_arrow 📩
    incoming_envelope 📨
    e-mail 📧
    love_letter 💌
    postbox 📮
    mailbox_closed 📪
    mailbox 📫
    mailbox_with_mail 📬
    mailbox_with_no_mail 📭
    package 📦
    postal_horn 📯
    inbox_tray 📥
    outbox_tray 📤
    scroll 📜
    page_with_curl 📃
    bookmark_tabs 📑
    bar_chart 📊
    chart_with_upwards_trend 📈
    chart_with_downwards_trend 📉
    page_facing_up 📄
    date 📅
    calendar 📆
    calendar_spiral 🗓
    card_index 📇
    card_box 🗃
    ballot_box 🗳
    file_cabinet 🗄
    clipboard 📋
    notepad_spiral 🗒
    file_folder 📁
    open_file_folder 📂
    dividers 🗂
    newspaper2 🗞
    newspaper 📰
    notebook 📓
    closed_book 📕
    green_book 📗
    blue_book 📘
    orange_book 📙
    notebook_with_decorative_cover 📔
    ledger 📒
    books 📚
    book 📖
    link 🔗
    paperclip 📎
    paperclips 🖇
    scissors ✂
    triangular_ruler 📐
    straight_ruler 📏
    pushpin 📌
    round_pushpin 📍
    triangular_flag_on_post 🚩
    flag_white 🏳
    flag_black 🏴
    closed_lock_with_key 🔐
    lock 🔒
    unlock 🔓
    lock_with_ink_pen 🔏
    pen_ballpoint 🖊
    pen_fountain 🖋
    black_nib ✒
    pencil 📝
    pencil2 ✏
    crayon 🖍
    paintbrush 🖌
    mag 🔍
    mag_right 🔎
    shopping_cart 🛒
    # symbols
    100 💯
    1234 🔢
    heart ❤
    yellow_heart 💛
    green_heart 💚
    blue_heart 💙
    purple_heart 💜
    broken_heart 💔
    heart_exclamation ❣
    two_hearts 💕
    revolving_hearts 💞
    heartbeat 💓
    heartpulse 💗
    sparkling_heart 💖
    cupid 💘
    gift_heart 💝
    heart_decoration 💟
    peace ☮
    cross ✝
    star_and_crescent ☪
    om_symbol 🕉
    wheel_of_dharma ☸
    star_of_david ✡
    six_pointed_star 🔯
    menorah 🕎
    yin_yang ☯
    orthodox_cross ☦
    place_of_worship 🛐
    ophiuchus ⛎
    aries ♈
    taurus ♉
    gemini ♊
    cancer ♋
    leo ♌
    virgo ♍
    libra ♎
    scorpius ♏
    sagittarius ♐
    capricorn ♑
    aquarius ♒
    pisces ♓
    id 🆔
    atom ⚛
    u7a7a 🈳
    u5272 🈹
    radioactive ☢
    biohazard ☣
    mobile_phone_off 📴
    vibration_mode 📳
    u6709 🈶
    u7121 🈚
    u7533 🈸
    u55b6 🈺
    u6708 🈷
    eight_pointed_black_star ✴
    vs 🆚
    accept 🉑
    white_flower 💮
    ideograph_advantage 🉐
    secret ㊙
    congratulations ㊗
    u5408 🈴
    u6e80 🈵
    u7981 🈲
    a 🅰
    b 🅱
    ab 🆎
    cl 🆑
    o2 🅾
    sos 🆘
    no_entry ⛔
    name_badge 📛
    no_entry_sign 🚫
    x ❌
    o ⭕
    anger 💢
    hotsprings ♨
    no_pedestrians 🚷
    do_not_litter 🚯
    no_bicycles 🚳
    non-potable_water 🚱
    underage 🔞
    no_mobile_phones 📵
    exclamation ❗
    grey_exclamation ❕
    question ❓
    grey_question ❔
    bangbang ‼
    interrobang ⁉
    low_brightness 🔅
    high_brightness 🔆
    trident 🔱
    fleur-de-lis ⚜
    part_alternation_mark 〽
    warning ⚠
    children_crossing 🚸
    beginner 🔰
    recycle ♻
    u6307 🈯
    chart 💹
    sparkle ❇
    eight_spoked_asterisk ✳
    negative_squared_cross_mark ❎
    white_check_mark ✅
    diamond_shape_with_a_dot_inside 💠
    cyclone 🌀
    loop ➿
    globe_with_meridians 🌐
    m Ⓜ
    atm 🏧
    sa 🈂
    passport_control 🛂
    customs 🛃
    baggage_claim 🛄
    left_luggage 🛅
    wheelchair ♿
    no_smoking 🚭
    wc 🚾
    parking 🅿
    potable_water 🚰
    mens 🚹
    womens 🚺
    baby_symbol 🚼
    restroom 🚻
    put_litter_in_its_place 🚮
    cinema 🎦
    signal_strength 📶
    koko 🈁
    ng 🆖
    ok 🆗
    up 🆙
    cool 🆒
    new 🆕
    free 🆓
    zero 0⃣
    one 1⃣
    two 2⃣
    three 3⃣
    four 4⃣
    five 5⃣
    six 6⃣
    seven 7⃣
    eight 8⃣
    nine 9⃣
    keycap_ten 🔟
    arrow_forward ▶
    pause_button ⏸
    play_pause ⏯
    stop_button ⏹
    record_button ⏺
    track_next ⏭
    track_previous ⏮
    fast_forward ⏩
    rewind ⏪
    twisted_rightwards_arrows 🔀
    repeat 🔁
    repeat_one 🔂
    arrow_backward ◀
    arrow_up_small 🔼
    arrow_down_small 🔽
    arrow_double_up ⏫
    arrow_double_down ⏬
    arrow_right ➡
    arrow_left ⬅
    arrow_up ⬆
    arrow_down ⬇
    arrow_upper_right ↗
    arrow_lower_right ↘
    arrow_lower_left ↙
    arrow_upper_left ↖
    arrow_up_down ↕
    left_right_arrow ↔
    arrows_counterclockwise 🔄
    arrow_right_hook ↪
    leftwards_arrow_with_hook ↩
    arrow_heading_up ⤴
    arrow_heading_down ⤵
    hash #⃣
    asterisk *⃣
    information_source ℹ
    abc 🔤
    abcd 🔡
    capital_abcd 🔠
    symbols 🔣
    musical_note 🎵
    notes 🎶
    wavy_dash 〰
    curly_loop ➰
    heavy_check_mark ✔
    arrows_clockwise 🔃
    heavy_plus_sign ➕
    heavy_minus_sign ➖
    heavy_division_sign ➗
    heavy_multiplication_x ✖
    heavy_dollar_sign 💲
    currency_exchange 💱
    copyright ©
    registered ®
    tm ™
    end 🔚
    back 🔙
    on 🔛
    top 🔝
    soon 🔜
    ballot_box_with_check ☑
    radio_button 🔘
    white_circle ⚪
    black_circle ⚫
    red_circle 🔴
    large_blue_circle 🔵
    small_orange_diamond 🔸
    small_blue_diamond 🔹
    large_orange_diamond 🔶
    large_blue_diamond 🔷
    small_red_triangle 🔺
    black_small_square ▪
    white_small_square ▫
    white_large_square ⬜
    small_red_triangle_down 🔻
    black_medium_square ◼
    white_medium_square ◻
    black_medium_small_square ◾
    white_medium_small_square ◽
    black_square_button 🔲
    white_square_button 🔳
    speaker 🔈
    sound 🔉
    loud_sound 🔊
    mute 🔇
    mega 📣
    loudspeaker 📢
    bell 🔔
    no_bell 🔕
    black_joker 🃏
    mahjong 🀄
    spades ♠
    clubs ♣
    hearts ♥
    diamonds ♦
    flower_playing_cards 🎴
    thought_balloon 💭
    anger_right 🗯
    speech_balloon 💬
    clock1 🕐
    clock2 🕑
    clock3 🕒
    clock4 🕓
    clock5 🕔
    clock6 🕕
    clock7 🕖
    clock8 🕗
    clock9 🕘
    clock10 🕙
    clock11 🕚
    clock12 🕛
    clock130 🕜
    clock230 🕝
    clock330 🕞
    clock430 🕟
    clock530 🕠
    clock630 🕡
    clock730 🕢
    clock830 🕣
    clock930 🕤
    clock1030 🕥
    clock1130 🕦
    clock1230 🕧
    eye_in_speech_bubble 👁🗨
    speech_left 🗨
    eject ⏏
    black_heart 🖤
    octagonal_sign 🛑
    # flags
    flag_ac 🇦🇨
    flag_af 🇦🇫
    flag_al 🇦🇱
    flag_dz 🇩🇿
    flag_ad 🇦🇩
    flag_ao 🇦🇴
    flag_ai 🇦🇮
    flag_ag 🇦🇬
    flag_ar 🇦🇷
    flag_am 🇦🇲
    flag_aw 🇦🇼
    flag_au 🇦🇺
    flag_at 🇦🇹
    flag_az 🇦🇿
    flag_bs 🇧🇸
    flag_bh 🇧🇭
    flag_bd 🇧🇩
    flag_bb 🇧🇧
    flag_by 🇧🇾
    flag_be 🇧🇪
    flag_bz 🇧🇿
    flag_bj 🇧🇯
    flag_bm 🇧🇲
    flag_bt 🇧🇹
    flag_bo 🇧🇴
    flag_ba 🇧🇦
    flag_bw 🇧🇼
    flag_br 🇧🇷
    flag_bn 🇧🇳
    flag_bg 🇧🇬
    flag_bf 🇧🇫
    flag_bi 🇧🇮
    flag_cv 🇨🇻
    flag_kh 🇰🇭
    flag_cm 🇨🇲
    flag_ca 🇨🇦
    flag_ky 🇰🇾
    flag_cf 🇨🇫
    flag_td 🇹🇩
    flag_cl 🇨🇱
    flag_co 🇨🇴
    flag_km 🇰🇲
    flag_cg 🇨🇬
    flag_cd 🇨🇩
    flag_cr 🇨🇷
    flag_hr 🇭🇷
    flag_cu 🇨🇺
    flag_cy 🇨🇾
    flag_cz 🇨🇿
    flag_dk 🇩🇰
    flag_dj 🇩🇯
    flag_dm 🇩🇲
    flag_do 🇩🇴
    flag_ec 🇪🇨
    flag_eg 🇪🇬
    flag_sv 🇸🇻
    flag_gq 🇬🇶
    flag_er 🇪🇷
    flag_ee 🇪🇪
    flag_et 🇪🇹
    flag_fk 🇫🇰
    flag_fo 🇫🇴
    flag_fj 🇫🇯
    flag_fi 🇫🇮
    flag_fr 🇫🇷
    flag_pf 🇵🇫
    flag_ga 🇬🇦
    flag_gm 🇬🇲
    flag_ge 🇬🇪
    flag_de 🇩🇪
    flag_gh 🇬🇭
    flag_gi 🇬🇮
    flag_gr 🇬🇷
    flag_gl 🇬🇱
    flag_gd 🇬🇩
    flag_gu 🇬🇺
    flag_gt 🇬🇹
    flag_gn 🇬🇳
    flag_gw 🇬🇼
    flag_gy 🇬🇾
    flag_ht 🇭🇹
    flag_hn 🇭🇳
    flag_hk 🇭🇰
    flag_hu 🇭🇺
    flag_is 🇮🇸
    flag_in 🇮🇳
    flag_id 🇮🇩
    flag_ir 🇮🇷
    flag_iq 🇮🇶
    flag_ie 🇮🇪
    flag_il 🇮🇱
    flag_it 🇮🇹
    flag_ci 🇨🇮
    flag_jm 🇯🇲
    flag_jp 🇯🇵
    flag_je 🇯🇪
    flag_jo 🇯🇴
    flag_kz 🇰🇿
    flag_ke 🇰🇪
    flag_ki 🇰🇮
    flag_xk 🇽🇰
    flag_kw 🇰🇼
    flag_kg 🇰🇬
    flag_la 🇱🇦
    flag_lv 🇱🇻
    flag_lb 🇱🇧
    flag_ls 🇱🇸
    flag_lr 🇱🇷
    flag_ly 🇱🇾
    flag_li 🇱🇮
    flag_lt 🇱🇹
    flag_lu 🇱🇺
    flag_mo 🇲🇴
    flag_mk 🇲🇰
    flag_mg 🇲🇬
    flag_mw 🇲🇼
    flag_my 🇲🇾
    flag_mv 🇲🇻
    flag_ml 🇲🇱
    flag_mt 🇲🇹
    flag_mh 🇲🇭
    flag_mr 🇲🇷
    flag_mu 🇲🇺
    flag_mx 🇲🇽
    flag_fm 🇫🇲
    flag_md 🇲🇩
    flag_mc 🇲🇨
    flag_mn 🇲🇳
    flag_me 🇲🇪
    flag_ms 🇲🇸
    flag_ma 🇲🇦
    flag_mz 🇲🇿
    flag_mm 🇲🇲
    flag_na 🇳🇦
    flag_nr 🇳🇷
    flag_np 🇳🇵
    flag_nl 🇳🇱
    flag_nc 🇳🇨
    flag_nz 🇳🇿
    flag_ni 🇳🇮
    flag_ne 🇳🇪
    flag_ng 🇳🇬
    flag_nu 🇳🇺
    flag_kp 🇰🇵
    flag_no 🇳🇴
    flag_om 🇴🇲
    flag_pk 🇵🇰
    flag_pw 🇵🇼
    flag_ps 🇵🇸
    flag_pa 🇵🇦
    flag_pg 🇵🇬
    flag_py 🇵🇾
    flag_pe 🇵🇪
    flag_ph 🇵🇭
    flag_pl 🇵🇱
    flag_pt 🇵🇹
    flag_pr 🇵🇷
    flag_qa 🇶🇦
    flag_ro 🇷🇴
    flag_ru 🇷🇺
    flag_rw 🇷🇼
    flag_sh 🇸🇭
    flag_kn 🇰🇳
    flag_lc 🇱🇨
    flag_vc 🇻🇨
    flag_ws 🇼🇸
    flag_sm 🇸🇲
    flag_st 🇸🇹
    flag_sa 🇸🇦
    flag_sn 🇸🇳
    flag_rs 🇷🇸
    flag_sc 🇸🇨
    flag_sl 🇸🇱
    flag_sg 🇸🇬
    flag_sk 🇸🇰
    flag_si 🇸🇮
    flag_sb 🇸🇧
    flag_so 🇸🇴
    flag_za 🇿🇦
    flag_kr 🇰🇷
    flag_es 🇪🇸
    flag_lk 🇱🇰
    flag_sd 🇸🇩
    flag_sr 🇸🇷
    flag_sz 🇸🇿
    flag_se 🇸🇪
    flag_ch 🇨🇭
    flag_sy 🇸🇾
    flag_tw 🇹🇼
    flag_tj 🇹🇯
    flag_tz 🇹🇿
    flag_th 🇹🇭
    flag_tl 🇹🇱
    flag_tg 🇹🇬
    flag_to 🇹🇴
    flag_tt 🇹🇹
    flag_tn 🇹🇳
    flag_tr 🇹🇷
    flag_tm 🇹🇲
    flag_tv 🇹🇻
    flag_ug 🇺🇬
    flag_ua 🇺🇦
    flag_ae 🇦🇪
    flag_gb 🇬🇧
    flag_us 🇺🇸
    flag_vi 🇻🇮
    flag_uy 🇺🇾
    flag_uz 🇺🇿
    flag_vu 🇻🇺
    flag_va 🇻🇦
    flag_ve 🇻🇪
    flag_vn 🇻🇳
    flag_wf 🇼🇫
    flag_eh 🇪🇭
    flag_ye 🇾🇪
    flag_zm 🇿🇲
    flag_zw 🇿🇼
    flag_re 🇷🇪
    flag_ax 🇦🇽
    flag_ta 🇹🇦
    flag_io 🇮🇴
    flag_bq 🇧🇶
    flag_cx 🇨🇽
    flag_cc 🇨🇨
    flag_gg 🇬🇬
    flag_im 🇮🇲
    flag_yt 🇾🇹
    flag_nf 🇳🇫
    flag_pn 🇵🇳
    flag_bl 🇧🇱
    flag_pm 🇵🇲
    flag_gs 🇬🇸
    flag_tk 🇹🇰
    flag_bv 🇧🇻
    flag_hm 🇭🇲
    flag_sj 🇸🇯
    flag_um 🇺🇲
    flag_ic 🇮🇨
    flag_ea 🇪🇦
    flag_cp 🇨🇵
    flag_dg 🇩🇬
    flag_as 🇦🇸
    flag_aq 🇦🇶
    flag_vg 🇻🇬
    flag_ck 🇨🇰
    flag_cw 🇨🇼
    flag_eu 🇪🇺
    flag_gf 🇬🇫
    flag_tf 🇹🇫
    flag_gp 🇬🇵
    flag_mq 🇲🇶
    flag_mp 🇲🇵
    flag_sx 🇸🇽
    flag_ss 🇸🇸
    flag_tc 🇹🇨
    flag_mf 🇲🇫
    """
}
