import SwiftUI

/// An app's pixel logo: a 16×16 sprite (one character per cell, "." = empty)
/// with its palette, plus two simplified redraws for small icons (owner,
/// 2026-10-04): `small`, 16×16 with a bolder silhouette and less inner
/// detail, for 32px; and `micro`, 8×8, for 16px, where a 16-cell sprite
/// cannot keep whole pixels.
///
/// Palette letters follow the owner's identity board (`suite
/// Identity.dc.html`): D = outline / deep shade, B = body, L = light, E = the
/// near-black cut-outs (eyes, slots, text lines), W = white sparkle.
public struct TicToolsLogo: Hashable, Sendable {
    public let id: String
    /// 16 rows of 16 cells, top row first.
    public let rows: [String]
    /// 16 rows of 16 cells: the simplified sprite for 32px icons (fewer inner
    /// details, solid shapes, clear gaps). Defaults to `rows`.
    public let small: [String]
    /// 8 rows of 8 cells: the same idea for 16px icons.
    public let micro: [String]
    public let palette: [Character: RetroTitlePixels.Shade]

    public init(id: String, rows: [String], small: [String]? = nil, micro: [String],
                palette: [Character: RetroTitlePixels.Shade]) {
        self.id = id
        self.rows = rows
        self.small = small ?? rows
        self.micro = micro
        self.palette = palette
    }

    /// The lit cells with their colours: the full sprite, or the `small` /
    /// `micro` redraw.
    public func cells(micro useMicro: Bool = false, small useSmall: Bool = false)
        -> [(x: Int, y: Int, key: Character, shade: RetroTitlePixels.Shade)] {
        var out: [(Int, Int, Character, RetroTitlePixels.Shade)] = []
        for (y, row) in (useMicro ? micro : useSmall ? small : rows).enumerated() {
            for (x, ch) in row.enumerated() where ch != "." {
                if let shade = palette[ch] { out.append((x, y, ch, shade)) }
            }
        }
        return out
    }

    /// The side of the sprite grid, in cells.
    public func side(micro useMicro: Bool = false) -> Int { useMicro ? 8 : 16 }
}

public extension TicToolsLogo {
    private static func shade(_ hex: Int) -> RetroTitlePixels.Shade { RetroTitlePixels.Shade(hex: hex) }

    /// Visualizer: Blob World's round lieutenant, verbatim from the identity
    /// board (`BLOB`, palette `BP`) and `BlobScene.js` SPRITE_GRIDS — the sprite
    /// on the shipping Visualizer icon.
    static let blob = TicToolsLogo(
        id: "blob",
        rows: [
            "......DDDD......",
            "....DDLLLLDD....",
            "..DDLLBBBBLLDD..",
            "..DLBBBBBBBBLD..",
            ".DLBBBBBBBBBBLD.",
            ".DLWEEEBBWEEEBD.",
            "DLBEEEEBBEEEEBLD",
            "DLBEEEEBBEEEEBBD",
            "DLBEEEEBBEEEEBBD",
            "DLBBBBBBBBBBBBBD",
            ".DBBBBBBBBBBBBD.",
            ".DBBBBBBBBBBBBD.",
            "..DBBBBBBBBBBD..",
            "..DDBBBBBBBBDD..",
            "....DDBBBBDD....",
            "......DDDD......",
        ],
        small: [
            "................",
            ".....DDDDDD.....",
            "...DDLLLLBBDD...",
            "..DLLBBBBBBBBD..",
            ".DLBBBBBBBBBBBD.",
            ".DBBEEEBBEEEBBD.",
            "DBBBEEEBBEEEBBBD",
            "DBBBEEEBBEEEBBBD",
            "DBBBBBBBBBBBBBBD",
            "DBBBBBBBBBBBBBBD",
            ".DBBBBBBBBBBBBD.",
            ".DBBBBBBBBBBBBD.",
            "..DBBBBBBBBBBD..",
            "...DDBBBBBBDD...",
            ".....DDDDDD.....",
            "................",
        ],
        micro: [
            "..DDDD..",
            ".DLLLLD.",
            "DLBBBBBD",
            "DBEBBEBD",
            "DBEBBEBD",
            "DBBBBBBD",
            ".DBBBBD.",
            "..DDDD..",
        ],
        palette: ["D": shade(0x6B2FB8), "L": shade(0xE2B8FF), "B": shade(0xA855FF),
                  "E": shade(0x0B0614), "W": shade(0xFFFFFF)])

    /// Voice Hub: the identity board's microphone (`MIC`, palette `MICP`) — the
    /// sprite on the shipping Voice Hub icon.
    static let microphone = TicToolsLogo(
        id: "microphone",
        rows: [
            "................",
            "......DDDD......",
            ".....DLLLLD.....",
            ".....DBBBBD.....",
            ".....DLLLLD.....",
            ".....DBBBBD.....",
            ".....DLLLLD.....",
            "..D..DBBBBD..D..",
            "..D..DBBBBD..D..",
            "..D...DDDD...D..",
            "...D........D...",
            "....DD....DD....",
            "......DDDD......",
            ".......DD.......",
            ".....DDDDDD.....",
            "................",
        ],
        small: [
            "................",
            "......DDDD......",
            ".....DLLLLD.....",
            ".....DBBBBD.....",
            ".....DBBBBD.....",
            ".....DBBBBD.....",
            ".....DBBBBD.....",
            ".DD..DBBBBD..DD.",
            ".DD..DBBBBD..DD.",
            ".DD...DDDD...DD.",
            "..DD........DD..",
            "...DDDDDDDDDD...",
            "......DDDD......",
            "......DDDD......",
            "....DDDDDDDD....",
            "................",
        ],
        micro: [
            "...DD...",
            "..DLLD..",
            "..DBBD..",
            ".DDLLDD.",
            ".D.DD.D.",
            "..D..D..",
            "...DD...",
            "..DDDD..",
        ],
        palette: ["D": shade(0xFF2E4D), "L": shade(0xFFD0D6), "B": shade(0xFF5A70)])

    /// Snippet Bar (new, 2026-10-04): a clipboard holding a few lines of text —
    /// a saved snippet, ready to paste.
    static let clipboard = TicToolsLogo(
        id: "clipboard",
        rows: [
            "................",
            "......DDDD......",
            "...DDDLWWLDDD...",
            "..DBBDDDDDDBBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEEEEELBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEEELLLBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEEEEELBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEELLLLBD..",
            "..DBLLLLLLLLBD..",
            "..DBBBBBBBBBBD..",
            "...DDDDDDDDDD...",
            "................",
        ],
        small: [
            "................",
            "......DWWD......",
            "...DDDWWWWDDD...",
            "..DBBBDDDDBBBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEEEEELBD..",
            "..DBLLLLLLLLBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEEEELLBD..",
            "..DBLLLLLLLLBD..",
            "..DBLLLLLLLLBD..",
            "..DBLEEELLLLBD..",
            "..DBLLLLLLLLBD..",
            "..DBBBBBBBBBBD..",
            "..DDDDDDDDDDDD..",
            "................",
        ],
        micro: [
            "..DWWD..",
            ".BBBBBB.",
            ".BLLLLB.",
            ".BEEELB.",
            ".BLLLLB.",
            ".BEELLB.",
            ".BLLLLB.",
            ".BBBBBB.",
        ],
        palette: ["D": shade(0x1E9E2A), "L": shade(0xB4F5A2), "B": shade(0x5BFF3C),
                  "E": shade(0x07140A), "W": shade(0xFFFFFF)])

    /// Services Hub (new, 2026-10-04): a rack of three service units, each with
    /// a drive slot and two lights — the stack it keeps running. The small
    /// redraws drop the rack posts and keep one slot and one light per unit;
    /// the 16px one shows two units, so the gap between them survives.
    static let serverStack = TicToolsLogo(
        id: "server-stack",
        rows: [
            "................",
            "..DDDDDDDDDDDD..",
            ".DLLLLLLLLLLLLD.",
            ".DBEEEEEBBBWBWD.",
            "..DDDDDDDDDDDD..",
            "...D........D...",
            "..DDDDDDDDDDDD..",
            ".DLLLLLLLLLLLLD.",
            ".DBEEEEEBBBWBWD.",
            "..DDDDDDDDDDDD..",
            "...D........D...",
            "..DDDDDDDDDDDD..",
            ".DLLLLLLLLLLLLD.",
            ".DBEEEEEBBBWBWD.",
            "..DDDDDDDDDDDD..",
            "................",
        ],
        small: [
            "................",
            ".DDDDDDDDDDDDDD.",
            ".DBBBBBBBBBBBBD.",
            ".DBEEEEEBBBBWBD.",
            ".DDDDDDDDDDDDDD.",
            "................",
            ".DDDDDDDDDDDDDD.",
            ".DBBBBBBBBBBBBD.",
            ".DBEEEEEBBBBWBD.",
            ".DDDDDDDDDDDDDD.",
            "................",
            ".DDDDDDDDDDDDDD.",
            ".DBBBBBBBBBBBBD.",
            ".DBEEEEEBBBBWBD.",
            ".DDDDDDDDDDDDDD.",
            "................",
        ],
        micro: [
            "BBBBBBBB",
            "BEEEBBWB",
            "BBBBBBBB",
            "........",
            "BBBBBBBB",
            "BEEEBBWB",
            "BBBBBBBB",
            "........",
        ],
        palette: ["D": shade(0xB8A000), "L": shade(0xFFF7A8), "B": shade(0xFFE600),
                  "E": shade(0x141204), "W": shade(0xFFFFFF)])

    /// A stand-in for an app without its own logo yet: a small CRT in the accent.
    static func placeholder(accent: RetroTitlePixels.Shade) -> TicToolsLogo {
        TicToolsLogo(
            id: "placeholder",
            rows: [
                "................",
                "................",
                "..DDDDDDDDDDDD..",
                "..DBBBBBBBBBBD..",
                "..DBEEEEEEEEBD..",
                "..DBEBEEEEBEBD..",
                "..DBEEEEEEEEBD..",
                "..DBEEEBBEEEBD..",
                "..DBEEEEEEEEBD..",
                "..DBBBBBBBBBBD..",
                "..DDDDDDDDDDDD..",
                "......DDDD......",
                "....DDDDDDDD....",
                "................",
                "................",
                "................",
            ],
            micro: [
                "........",
                "DDDDDDDD",
                "DEEEEEED",
                "DEBEEBED",
                "DEEBBEED",
                "DDDDDDDD",
                "..DDDD..",
                "........",
            ],
            palette: ["D": accent.keeping(0.6, toward: RetroTitlePixels.floor), "B": accent,
                      "E": RetroTitlePixels.floor])
    }
}

/// The brand's pixel logo, flat and crisp: whole points per cell (the default
/// 1pt cell makes a 16pt logo; use 2 for 32pt). For a Retro header or an
/// empty state. `micro` draws the 8×8 redraw.
public struct TicToolsPixelLogo: View {
    @Environment(\.ticToolsBrand) private var environmentBrand
    private let brand: TicToolsBrand?
    private let cell: CGFloat
    private let micro: Bool
    private let monochrome: Color?

    /// - Parameters:
    ///   - brand: the app; nil uses the brand set by `themeRoot`.
    ///   - cell: points per sprite cell (whole points stay crisp at 1x).
    ///   - micro: draw the 8×8 redraw instead of the 16×16 sprite.
    ///   - monochrome: draw every cell in this one colour (e.g. a dimmed mark).
    public init(brand: TicToolsBrand? = nil, cell: CGFloat = 1, micro: Bool = false, monochrome: Color? = nil) {
        self.brand = brand
        self.cell = max(cell, 0.5)
        self.micro = micro
        self.monochrome = monochrome
    }

    public var body: some View {
        let logo = (brand ?? environmentBrand).logo
        let side = CGFloat(logo.side(micro: micro)) * cell
        let cells = logo.cells(micro: micro)
        let cell = cell
        let monochrome = monochrome
        Canvas { context, _ in
            for c in cells {
                // A one-colour mark drops the near-black cut-outs, so they stay holes.
                if monochrome != nil && c.key == "E" { continue }
                context.fill(Path(CGRect(x: CGFloat(c.x) * cell, y: CGFloat(c.y) * cell, width: cell, height: cell)),
                             with: .color(monochrome ?? c.shade.color))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
