import Foundation

nonisolated extension PackageShape {
    static func name(of shape: PackageShape?) -> String { String(localized: shape?.name ?? .shapeNone) }

    private var name: LocalizedStringResource {
        switch self {
        case .tin: .shapeTin
        case .can: .shapeCan
        case .jar: .shapeJar
        case .bottle: .shapeBottle
        case .carton: .shapeCarton
        case .box: .shapeBox
        case .bag: .shapeBag
        case .pouch: .shapePouch
        case .tub: .shapeTub
        case .tube: .shapeTube
        case .shaker: .shapeShaker
        case .tray: .shapeTray
        case .punnet: .shapePunnet
        case .bar: .shapeBar
        case .loaf: .shapeLoaf
        case .wedge: .shapeWedge
        case .net: .shapeNet
        case .block: .shapeBlock
        case .pack: .shapePack
        case .cone: .shapeCone
        case .jug: .shapeJug
        case .bunch: .shapeBunch
        case .fruit: .shapeFruit
        case .head: .shapeHead
        case .clamshell: .shapeClamshell
        case .sausage: .shapeSausage
        case .wine: .shapeWine
        case .beer: .shapeBeer
        case .soda: .shapeSoda
        case .sodaglass: .shapeSodaglass
        case .crate: .shapeCrate
        case .multipack: .shapeMultipack
        case .portion: .shapePortion
        case .foil: .shapeFoil
        case .babyjar: .shapeBabyjar
        case .bucket: .shapeBucket
        case .sack: .shapeSack
        case .cup: .shapeCup
        case .canister: .shapeCanister
        case .squeeze: .shapeSqueeze
        case .oiltin: .shapeOiltin
        case .juicebox: .shapeJuicebox
        case .jerrycan: .shapeJerrycan
        case .flattin: .shapeFlattin
        case .filmtray: .shapeFilmtray
        case .sachet: .shapeSachet
        case .spout: .shapeSpout
        case .container: .shapeContainer
        case .zipbag: .shapeZipbag
        case .wheel: .shapeWheel
        case .parcel: .shapeParcel
        case .roll: .shapeRoll
        case .butter: .shapeButter
        case .vacuum: .shapeVacuum
        case .baginbox: .shapeBaginbox
        case .sixpack: .shapeSixpack
        case .sparkling: .shapeSparkling
        case .spirits: .shapeSpirits
        case .spray: .shapeSpray
        case .dasher: .shapeDasher
        case .mill: .shapeMill
        case .clipjar: .shapeClipjar
        case .capsules: .shapeCapsules
        case .spaghetti: .shapeSpaghetti
        case .veg: .shapeVeg
        case .bulb: .shapeBulb
        case .herbpot: .shapeHerbpot
        case .baguette: .shapeBaguette
        case .bun: .shapeBun
        case .popsicle: .shapePopsicle
        case .other: .shapeOther
        }
    }
}
