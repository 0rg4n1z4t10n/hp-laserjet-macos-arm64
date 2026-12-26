// SPDX-License-Identifier: Apache-2.0

// The paper sizes of the PPDs, with the paper code (DMPAPER) each is sent as.

public struct Paper {
    public let name: String       // PPD PageSize name
    public let widthPt: Double
    public let heightPt: Double
    public let code: Int          // DMPAPER code
}

public let papers: [Paper] = [
    Paper(name: "Letter", widthPt: 612, heightPt: 792, code: 1),
    Paper(name: "Legal", widthPt: 612, heightPt: 1008, code: 5),
    Paper(name: "Executive", widthPt: 522, heightPt: 756, code: 7),
    Paper(name: "A4", widthPt: 595, heightPt: 842, code: 9),
    Paper(name: "A5", widthPt: 420, heightPt: 595, code: 11),
    Paper(name: "B5", widthPt: 516, heightPt: 729, code: 13),
    Paper(name: "Env10", widthPt: 297, heightPt: 684, code: 20),
    Paper(name: "EnvDL", widthPt: 312, heightPt: 624, code: 27),
    Paper(name: "EnvC5", widthPt: 459, heightPt: 649, code: 28),
    Paper(name: "EnvISOB5", widthPt: 499, heightPt: 709, code: 34),
    Paper(name: "EnvMonarch", widthPt: 279, heightPt: 540, code: 37),
]

/// Finds the paper by its PPD name, else the nearest standard size.
/// `exact` is false when the size was not close to a standard one.
public func findPaper(name: String?, widthPt: Double, heightPt: Double) -> (paper: Paper, exact: Bool) {
    if let name = name, !name.isEmpty {
        let lower = name.lowercased()
        if let p = papers.first(where: { $0.name.lowercased() == lower }) {
            return (p, true)
        }
    }
    var best = papers[0]
    var bestd = 1e9
    for p in papers {
        let d = abs(p.widthPt - widthPt) + abs(p.heightPt - heightPt)
        if d < bestd {
            bestd = d
            best = p
        }
    }
    return (best, bestd <= 6)
}
