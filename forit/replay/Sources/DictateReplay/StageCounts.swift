// One aggregate object per corpus. No intermediate strings, markers or hashes leave memory.
struct StageCounts {
    private(set) var values = [
        "observed": 0, "preNonempty": 0, "personalNonempty": 0, "companyNonempty": 0,
        "unchanged": 0, "personalOnly": 0, "companyOnly": 0, "both": 0, "netChanged": 0, "restored": 0,
    ]

    mutating func observe(_ input: String, _ personal: String, _ final: String) {
        let personalChanged = !input.utf8.elementsEqual(personal.utf8)
        let companyChanged = !personal.utf8.elementsEqual(final.utf8)
        let netChanged = !input.utf8.elementsEqual(final.utf8)
        let category: String
        switch (personalChanged, companyChanged) {
        case (false, false): category = "unchanged"
        case (true, false): category = "personalOnly"
        case (false, true): category = "companyOnly"
        case (true, true): category = "both"
        }
        values["observed", default: 0] += 1
        values[category, default: 0] += 1
        if !input.isEmpty { values["preNonempty", default: 0] += 1 }
        if !personal.isEmpty { values["personalNonempty", default: 0] += 1 }
        if !final.isEmpty { values["companyNonempty", default: 0] += 1 }
        if netChanged { values["netChanged", default: 0] += 1 }
        if personalChanged && companyChanged && !netChanged { values["restored", default: 0] += 1 }
    }
}
