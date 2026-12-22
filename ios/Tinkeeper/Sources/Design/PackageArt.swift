import SwiftUI

/// The three colours of a drawing: body, label and detail.
nonisolated struct PackageColors: Hashable {
    let body: UInt32
    let label: UInt32
    let detail: UInt32
}

/// What a package looks like, decided by its shape and product alone.
nonisolated struct PackageArt: Hashable {
    enum Drawing: Hashable, CaseIterable {
        case tin, can, jar, bottle, carton, tallBox, flatBox, bag, pouch, tub, tube, shaker, tray, punnet, bar, loaf,
            wedge, net, block, pack, cone, jug, bunch, fruit, head, clamshell, sausage, wine, beer, crate, multipack,
            portion, foil, babyjar, bucket, sack, cup, canister, squeeze, oiltin, juicebox, jerrycan, parcel
    }

    let drawing: Drawing
    let colors: PackageColors

    init(_ drawing: Drawing, _ colors: PackageColors) {
        self.drawing = drawing
        self.colors = colors
    }

    init(shape: PackageShape, productId: UUID) {
        let hash = Self.stableHash(productId)
        let drawing: Drawing = switch shape {
        case .tin: .tin
        case .jar: .jar
        case .bottle: .bottle
        case .carton: .carton
        // Spaghetti or fish fingers: the contract does not say which kind of box it is.
        case .box: hash >> 35 & 1 == 0 ? .tallBox : .flatBox
        case .bag: .bag
        case .tub: .tub
        case .tube: .tube
        case .tray: .tray
        case .can: .can
        case .pouch: .pouch
        case .shaker: .shaker
        case .punnet: .punnet
        case .bar: .bar
        case .loaf: .loaf
        case .wedge: .wedge
        case .net: .net
        case .block: .block
        case .pack: .pack
        case .cone: .cone
        case .jug: .jug
        case .bunch: .bunch
        case .fruit: .fruit
        case .head: .head
        case .clamshell: .clamshell
        case .sausage: .sausage
        case .wine: .wine
        case .beer: .beer
        case .crate: .crate
        case .multipack: .multipack
        case .portion: .portion
        case .foil: .foil
        case .babyjar: .babyjar
        case .bucket: .bucket
        case .sack: .sack
        case .cup: .cup
        case .canister: .canister
        case .squeeze: .squeeze
        case .oiltin: .oiltin
        case .juicebox: .juicebox
        case .jerrycan: .jerrycan
        case .other: .parcel
        }
        let palette = Self.palette(for: drawing)
        self.init(drawing, palette[Int(hash % UInt64(palette.count))])
    }

    /// At scale 1, in points.
    var size: CGSize {
        switch drawing {
        case .tin: CGSize(width: 18, height: 24)
        case .jar: CGSize(width: 20, height: 25)
        case .bottle: CGSize(width: 15, height: 42)
        case .carton: CGSize(width: 17, height: 38)
        case .tallBox: CGSize(width: 12, height: 42)
        case .flatBox: CGSize(width: 34, height: 23)
        case .bag: CGSize(width: 34, height: 34)
        case .tub: CGSize(width: 28, height: 20)
        case .tube: CGSize(width: 14, height: 38)
        case .tray: CGSize(width: 44, height: 22)
        case .can: CGSize(width: 14, height: 28)
        case .pouch: CGSize(width: 24, height: 32)
        case .shaker: CGSize(width: 12, height: 30)
        case .punnet: CGSize(width: 30, height: 20)
        case .bar: CGSize(width: 36, height: 12)
        case .loaf: CGSize(width: 36, height: 22)
        case .wedge: CGSize(width: 30, height: 18)
        case .net: CGSize(width: 26, height: 30)
        case .block: CGSize(width: 34, height: 18)
        case .pack: CGSize(width: 32, height: 28)
        case .cone: CGSize(width: 18, height: 38)
        case .jug: CGSize(width: 26, height: 36)
        case .bunch: CGSize(width: 31, height: 26)
        case .fruit: CGSize(width: 21, height: 24)
        case .head: CGSize(width: 30, height: 24)
        case .clamshell: CGSize(width: 36, height: 24)
        case .sausage: CGSize(width: 42, height: 14)
        case .wine: CGSize(width: 12, height: 44)
        case .beer: CGSize(width: 14, height: 31)
        case .crate: CGSize(width: 36, height: 30)
        case .multipack: CGSize(width: 40, height: 20)
        case .portion: CGSize(width: 16, height: 13)
        case .foil: CGSize(width: 40, height: 18)
        case .babyjar: CGSize(width: 18, height: 17)
        case .bucket: CGSize(width: 28, height: 30)
        case .sack: CGSize(width: 30, height: 40)
        case .cup: CGSize(width: 22, height: 32)
        case .canister: CGSize(width: 16, height: 40)
        case .squeeze: CGSize(width: 18, height: 36)
        case .oiltin: CGSize(width: 22, height: 34)
        case .juicebox: CGSize(width: 18, height: 30)
        case .jerrycan: CGSize(width: 28, height: 40)
        case .parcel: CGSize(width: 22, height: 28)
        }
    }

    /// The scale at which it fills the space, but not larger than `limit`.
    func scale(filling space: CGSize, limit: CGFloat = 1.55) -> CGFloat {
        min(space.width / size.width, space.height / size.height, limit)
    }

    /// FNV-1a. Swift's own hashes differ at every launch.
    static func stableHash(_ id: UUID) -> UInt64 {
        withUnsafeBytes(of: id.uuid) { bytes in
            bytes.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        }
    }

    static func palette(for drawing: Drawing) -> [PackageColors] {
        switch drawing {
        case .tin: [teal, tomato, plum, amber, navy, basil]
        case .jar: [apricot, honey, berry, olive]
        case .bottle: [wine, bottleGreen, amberGlass, seaGlass]
        case .carton: [apple, milk, orange, blush]
        case .tallBox: [pasta, brick, forest, ochre]
        case .flatBox: [brick, forest, ice, ochre]
        case .bag: [wrap, coffee, pea, frost]
        case .tub: [cream, mint, blush, milk]
        case .tube: [paste, mustard, mint, milk]
        case .tray: [darkEggs, eggs, blueEggs]
        case .can: [cola, lemon, energy, sparkle]
        case .pouch: [soup, rice, baby, lentil]
        case .shaker: [salt, pepper, paprika, herbs]
        case .punnet: [strawberry, blueberry, raspberry, cherryTomato]
        case .bar: [milkChocolate, darkChocolate, butter, nut]
        case .loaf: [wheat, rye, whiteBread, seeded]
        case .wedge: [gouda, emmental, blueCheese, cheddar]
        case .net: [onion, potato, lemonNet, redOnion]
        case .block: [tofu, smokedTofu, feta, youngGouda]
        case .pack: [ham, salamiSlices, turkey, cheeseSlices]
        case .cone: [vanillaCone, chocolateCone, strawberryCone, pistachioCone]
        case .jug: [wholeMilk, lowFatMilk, skimmedMilk, buttermilk]
        case .bunch: [banana, plantain, redBanana, parsley]
        case .fruit: [redApple, greenApple, fruitLemon, avocado]
        case .head: [lettuce, cabbage, redCabbage, cauliflower]
        case .clamshell: [babySpinach, mushroom, rocket, radicchio]
        case .sausage: [salami, chorizo, fuet, cervelat]
        case .wine: [bordeaux, riesling, roseWine, chardonnay]
        case .beer: [lager, pilsner, ale, stout]
        case .crate: [aleCrate, lagerCrate, pilsCrate, waterCrate]
        case .multipack: [multipackStrawberry, multipackVanilla, multipackBlueberry, multipackPeach]
        case .portion: [portionButter, portionJam, portionHoney, portionStock]
        case .foil: [foilLasagne, foilCurry, foilGreens, foilNoodles]
        case .babyjar: [babyjarCarrot, babyjarPea, babyjarBanana, babyjarPlum]
        case .bucket: [bucketYoghurt, sauerkraut, quark, bucketPickle]
        case .sack: [sackFlour, sackRice, sackPotato, sackSugar]
        case .cup: [noodleChicken, noodleBeef, noodleShrimp, noodleVegetable]
        case .canister: [crispsOriginal, crispsOnion, oats, cocoa]
        case .squeeze: [ketchup, mayonnaise, squeezeHoney, squeezeMustard]
        case .oiltin: [oliveTin, sunflowerTin, syrupTin, chiliOilTin]
        case .juicebox: [juiceApple, juiceOrange, juiceBerry, juiceCream]
        case .jerrycan: [stillWater, sparklingWater, fryingOil, jerrycanVinegar]
        case .parcel: [kraft, sage, slate, clay]
        }
    }

    static let tomato = PackageColors(body: 0xC23B2B, label: 0xF7E9D2, detail: 0x222222)
    static let basil = PackageColors(body: 0x2F7350, label: 0xE8583D, detail: 0x222222)
    static let teal = PackageColors(body: 0x4C8F9B, label: 0xFFFFFF, detail: 0x222222)
    static let amber = PackageColors(body: 0xD39B35, label: 0xFFF2D2, detail: 0x222222)
    static let plum = PackageColors(body: 0x7D4A70, label: 0xF4DDE9, detail: 0x222222)
    static let navy = PackageColors(body: 0x355F96, label: 0xF6E3AE, detail: 0x222222)

    static let apricot = PackageColors(body: 0xE08A2C, label: 0xFDF3DF, detail: 0x4B5A53)
    static let honey = PackageColors(body: 0xD8A021, label: 0xFFF6DC, detail: 0x8A5A12)
    static let berry = PackageColors(body: 0xA83A4E, label: 0xFBEBE6, detail: 0x5E6B65)
    static let olive = PackageColors(body: 0x7C8B3A, label: 0xF7F3DC, detail: 0x4A5426)

    static let bottleGreen = PackageColors(body: 0x4B6B2A, label: 0xF3EAD0, detail: 0x2F3A22)
    static let wine = PackageColors(body: 0x7A3344, label: 0xF5E9DC, detail: 0x4A1D29)
    static let amberGlass = PackageColors(body: 0x9A5F24, label: 0xFAEFD6, detail: 0x5C3711)
    static let seaGlass = PackageColors(body: 0x4F8A80, label: 0xF1F5EC, detail: 0x2C534C)

    static let apple = PackageColors(body: 0x8FAE3A, label: 0xFBF7E4, detail: 0x5F7A1F)
    static let milk = PackageColors(body: 0x7F9DB3, label: 0xF4F1E8, detail: 0x37505F)
    static let orange = PackageColors(body: 0xE39A3B, label: 0xFFF5E0, detail: 0xA8601A)
    static let blush = PackageColors(body: 0xCF7F78, label: 0xFCF0EA, detail: 0x8E423F)

    static let pasta = PackageColors(body: 0x24508F, label: 0xF6E3AE, detail: 0xCF9D3A)
    static let ice = PackageColors(body: 0x2C6EA6, label: 0xCFE6F5, detail: 0xD98F35)
    static let brick = PackageColors(body: 0xB8452F, label: 0xF8E6C8, detail: 0xD39B35)
    static let forest = PackageColors(body: 0x33704F, label: 0xEDF0D2, detail: 0xB99A3E)
    static let ochre = PackageColors(body: 0xC78A2B, label: 0xFFF1CF, detail: 0x9A5F24)

    static let wrap = PackageColors(body: 0xB5532F, label: 0xF6DDCF, detail: 0xE9C78D)
    static let coffee = PackageColors(body: 0x5E4636, label: 0xE9DCCB, detail: 0xA87B52)
    static let pea = PackageColors(body: 0x4F8046, label: 0xDFEBCB, detail: 0x9CC069)
    static let frost = PackageColors(body: 0x3E7CA8, label: 0xDCEBF4, detail: 0xF0D9A8)

    static let cream = PackageColors(body: 0xE3C77E, label: 0xFFF9E8, detail: 0xB0842B)
    static let mint = PackageColors(body: 0x6FA894, label: 0xF2F8F2, detail: 0x3D7463)
    static let paste = PackageColors(body: 0xC23B2B, label: 0xF7E9D2, detail: 0x2F7350)
    static let mustard = PackageColors(body: 0xDDAE34, label: 0xFFF7DD, detail: 0xA33B26)

    static let eggs = PackageColors(body: 0x93A39D, label: 0xD9A066, detail: 0x73857E)
    static let darkEggs = PackageColors(body: 0xA99C88, label: 0xE8CDA8, detail: 0x857861)
    static let blueEggs = PackageColors(body: 0x8197A8, label: 0xE0B184, detail: 0x637A8B)

    static let kraft = PackageColors(body: 0xC09A6B, label: 0xF8EEDC, detail: 0x8A673C)
    static let sage = PackageColors(body: 0x8BA58B, label: 0xF3F6EA, detail: 0x57735A)
    static let slate = PackageColors(body: 0x74889A, label: 0xEEF3F6, detail: 0x495C6C)
    static let clay = PackageColors(body: 0xBE7257, label: 0xFAEBE1, detail: 0x874630)

    static let cola = PackageColors(body: 0xB3262B, label: 0xF6F1EA, detail: 0x222222)
    static let lemon = PackageColors(body: 0xC9C53A, label: 0x2F6B3A, detail: 0xF7F3D0)
    static let energy = PackageColors(body: 0x2B3C66, label: 0xC8D2DC, detail: 0xE2B23A)
    static let sparkle = PackageColors(body: 0x3F9AA3, label: 0xF1F7F6, detail: 0x1F5A60)

    static let soup = PackageColors(body: 0xD97A2B, label: 0xFDF0DE, detail: 0x8C4614)
    static let rice = PackageColors(body: 0xE6D6B0, label: 0x5E7A3C, detail: 0xA6894E)
    static let baby = PackageColors(body: 0x8CB4CF, label: 0xFFFFFF, detail: 0xE07F6A)
    static let lentil = PackageColors(body: 0x7A5A3A, label: 0xF0E3CF, detail: 0xC79A52)

    static let salt = PackageColors(body: 0x3F6FA8, label: 0xF3F6FA, detail: 0x2A4C78)
    static let pepper = PackageColors(body: 0x3B3A38, label: 0xE6E1D6, detail: 0x8A6B3F)
    static let paprika = PackageColors(body: 0xB8402A, label: 0xFBEBD9, detail: 0x6E2416)
    static let herbs = PackageColors(body: 0x5C7F3C, label: 0xF1F4E4, detail: 0x3A5525)

    static let strawberry = PackageColors(body: 0xD2352F, label: 0xD7E6DA, detail: 0x5C8A4A)
    static let blueberry = PackageColors(body: 0x3D4F8C, label: 0xE4E9E2, detail: 0x7A8F6A)
    static let raspberry = PackageColors(body: 0xC03458, label: 0xF0E2E6, detail: 0x8E5068)
    static let cherryTomato = PackageColors(body: 0xDA4A2A, label: 0xD9C29A, detail: 0x9C7A44)

    static let milkChocolate = PackageColors(body: 0x6B3F2A, label: 0xEBD3A8, detail: 0xC9A04E)
    static let darkChocolate = PackageColors(body: 0x2E2420, label: 0xC94F3D, detail: 0x8E8A86)
    static let butter = PackageColors(body: 0xF1D27A, label: 0xFFFDF4, detail: 0x2F5D9A)
    static let nut = PackageColors(body: 0x355F96, label: 0xF4E1B5, detail: 0xB98A4A)

    static let wheat = PackageColors(body: 0xC98A43, label: 0xFBF3E2, detail: 0x8E5A22)
    static let rye = PackageColors(body: 0x6E4A30, label: 0xEFE2CF, detail: 0x3F2A1B)
    static let whiteBread = PackageColors(body: 0xE2B77A, label: 0xFFFFFF, detail: 0xB07E3E)
    static let seeded = PackageColors(body: 0x9C6A3A, label: 0xF3E8D2, detail: 0xE8D7A6)

    static let gouda = PackageColors(body: 0xF2C64E, label: 0xD9A42E, detail: 0xC0392B)
    static let emmental = PackageColors(body: 0xF4DE8A, label: 0xDCC06A, detail: 0xC9A44A)
    static let blueCheese = PackageColors(body: 0xEFEADB, label: 0x6F87A6, detail: 0xC7BFA8)
    static let cheddar = PackageColors(body: 0xE9922E, label: 0xC8761E, detail: 0x2F2B28)

    static let onion = PackageColors(body: 0xC98B3A, label: 0xF4E6CC, detail: 0xB33A2E)
    static let potato = PackageColors(body: 0xC9A46A, label: 0xF1E7D2, detail: 0x5A4A36)
    static let lemonNet = PackageColors(body: 0xE6C229, label: 0xFFFFFF, detail: 0x3F7D3A)
    static let redOnion = PackageColors(body: 0x8E3B5A, label: 0xF6E5EC, detail: 0xD9A441)

    static let tofu = PackageColors(body: 0xEFE3C8, label: 0x4F8A4B, detail: 0xD3C6A4)
    static let smokedTofu = PackageColors(body: 0xB98350, label: 0x3B3A38, detail: 0x94643A)
    static let feta = PackageColors(body: 0xE9ECEA, label: 0x2F6DA8, detail: 0xBFCBD0)
    static let youngGouda = PackageColors(body: 0xF0C955, label: 0xC0392B, detail: 0xD2A336)

    static let ham = PackageColors(body: 0xE59A97, label: 0xFBF1EA, detail: 0xB5475A)
    static let salamiSlices = PackageColors(body: 0xA83A35, label: 0xF7E9D2, detail: 0x3B3A38)
    static let turkey = PackageColors(body: 0xE8C9A0, label: 0xFFF9EE, detail: 0x4B7F8C)
    static let cheeseSlices = PackageColors(body: 0xF0C04A, label: 0xFFF8E0, detail: 0x3E7A4E)

    static let vanillaCone = PackageColors(body: 0xC98F4E, label: 0xFBEFC9, detail: 0x7A4A24)
    static let chocolateCone = PackageColors(body: 0xB5793F, label: 0x6B3F2A, detail: 0xE3C08A)
    static let strawberryCone = PackageColors(body: 0xD9A566, label: 0xEE9FAE, detail: 0xB23A55)
    static let pistachioCone = PackageColors(body: 0xCF9C5C, label: 0xB9CC8A, detail: 0x55753A)

    static let wholeMilk = PackageColors(body: 0xC5D5DE, label: 0xFFFFFF, detail: 0x2F5D9A)
    static let lowFatMilk = PackageColors(body: 0xCADCD2, label: 0xFFFFFF, detail: 0x3F8A5C)
    static let skimmedMilk = PackageColors(body: 0xCDD5DF, label: 0xFFFFFF, detail: 0xC0392B)
    static let buttermilk = PackageColors(body: 0xEADFC2, label: 0xFFFBEF, detail: 0xD08A2C)
    static let banana = PackageColors(body: 0xF0C93A, label: 0xF7F1E1, detail: 0x8A6A2C)
    static let plantain = PackageColors(body: 0x8FAA3F, label: 0xF6F0D6, detail: 0x55652A)
    static let redBanana = PackageColors(body: 0xA9523F, label: 0xF6E2CF, detail: 0x5E2C24)
    static let parsley = PackageColors(body: 0x4D8A45, label: 0xE3C98F, detail: 0x2E5A30)

    static let redApple = PackageColors(body: 0xC5382F, label: 0x6F9A45, detail: 0x6B4A2E)
    static let greenApple = PackageColors(body: 0x9CBB45, label: 0x4F7F3A, detail: 0x6B4A2E)
    static let fruitLemon = PackageColors(body: 0xEBC934, label: 0x5E8E40, detail: 0x7A6330)
    static let avocado = PackageColors(body: 0x4A5E33, label: 0x86A852, detail: 0x6E5236)

    static let lettuce = PackageColors(body: 0xA9C95A, label: 0xDDEBAE, detail: 0x6E9C3C)
    static let cabbage = PackageColors(body: 0xBCD0A0, label: 0xEEF4DE, detail: 0x7FA072)
    static let redCabbage = PackageColors(body: 0x7E4472, label: 0xD9B3CF, detail: 0x56305A)
    static let cauliflower = PackageColors(body: 0xF1E8D0, label: 0xD3C5A0, detail: 0x7C9F4E)

    static let babySpinach = PackageColors(body: 0x3F7A3E, label: 0xF4F5E6, detail: 0xC3D3CC)
    static let mushroom = PackageColors(body: 0xB98F68, label: 0xFBF4E8, detail: 0xCDD5D4)
    static let rocket = PackageColors(body: 0x7DA045, label: 0x3E5A33, detail: 0xCAD6CB)
    static let radicchio = PackageColors(body: 0x8A3350, label: 0xF8EAEC, detail: 0xCFD3D8)

    static let salami = PackageColors(body: 0x8E2F2F, label: 0xF6EAD8, detail: 0xD9B98C)
    static let chorizo = PackageColors(body: 0xBC4526, label: 0xF9E3B4, detail: 0x6E2418)
    static let fuet = PackageColors(body: 0xCDBFAE, label: 0xA33A32, detail: 0x8C7A66)
    static let cervelat = PackageColors(body: 0xA8604A, label: 0xF3EBDD, detail: 0x4F6B3F)
    static let bordeaux = PackageColors(body: 0x3F5538, label: 0xF5ECD7, detail: 0x7C2338)
    static let riesling = PackageColors(body: 0x6F8B3D, label: 0xFBF7E6, detail: 0xC79F3C)
    static let roseWine = PackageColors(body: 0xDB8E86, label: 0xFFF6F0, detail: 0xA84A5C)
    static let chardonnay = PackageColors(body: 0xCDB75C, label: 0xFDF8E4, detail: 0x4C6440)

    static let lager = PackageColors(body: 0x8F5423, label: 0xF7E8C6, detail: 0xC8982F)
    static let pilsner = PackageColors(body: 0x47743F, label: 0xF6F3E4, detail: 0xB5382C)
    static let ale = PackageColors(body: 0x6E371B, label: 0xE5B04A, detail: 0x2F5D4A)
    static let stout = PackageColors(body: 0x4A352B, label: 0xEADCC0, detail: 0xA3813F)

    static let aleCrate = PackageColors(body: 0xB93A2C, label: 0xF8E8CC, detail: 0x7A4519)
    static let lagerCrate = PackageColors(body: 0xD9A233, label: 0xFFF5DA, detail: 0x6B3F1C)
    static let pilsCrate = PackageColors(body: 0x2F6B4C, label: 0xF1F0DA, detail: 0x7D9A45)
    static let waterCrate = PackageColors(body: 0x2F6A9E, label: 0xEAF3F8, detail: 0x86B4C6)
    static let multipackStrawberry = PackageColors(body: 0xC8455A, label: 0xF6DCDD, detail: 0x8E2B3E)
    static let multipackVanilla = PackageColors(body: 0xE0B040, label: 0xF7EBC8, detail: 0x9A6B1E)
    static let multipackBlueberry = PackageColors(body: 0x5A64A8, label: 0xDDDFF0, detail: 0x363E78)
    static let multipackPeach = PackageColors(body: 0xE58A5A, label: 0xFBE3D3, detail: 0xA5502A)

    static let portionButter = PackageColors(body: 0xE9C55C, label: 0xFFF6D8, detail: 0x2F5D9A)
    static let portionJam = PackageColors(body: 0xB23A4C, label: 0xF6D9D6, detail: 0x6E1F30)
    static let portionHoney = PackageColors(body: 0xD99A2B, label: 0xFBE9BE, detail: 0x7E4E14)
    static let portionStock = PackageColors(body: 0xC9A23A, label: 0xB5362B, detail: 0xF6E7B8)

    static let foilLasagne = PackageColors(body: 0xB8402F, label: 0xF8E4C6, detail: 0xD9A03A)
    static let foilCurry = PackageColors(body: 0xD08A2A, label: 0xFFF0CC, detail: 0x7C3F1C)
    static let foilGreens = PackageColors(body: 0x4E7F4A, label: 0xEAF1D8, detail: 0xA9C46C)
    static let foilNoodles = PackageColors(body: 0x3D5F86, label: 0xE6EDF3, detail: 0xD9824A)

    static let babyjarCarrot = PackageColors(body: 0xE5853A, label: 0xFFF3E2, detail: 0x4F8A5A)
    static let babyjarPea = PackageColors(body: 0x86A94C, label: 0xF5F7E2, detail: 0xD98A3D)
    static let babyjarBanana = PackageColors(body: 0xE8C45A, label: 0xFFFAE6, detail: 0x4A87A8)
    static let babyjarPlum = PackageColors(body: 0x8A5480, label: 0xF7E8F2, detail: 0xC9974A)
    static let bucketYoghurt = PackageColors(body: 0xE2D3B4, label: 0x4F86B5, detail: 0x2F5F8C)
    static let sauerkraut = PackageColors(body: 0xDDD08A, label: 0x6B7F2E, detail: 0x4A5A1E)
    static let quark = PackageColors(body: 0x7FB0C9, label: 0xFFFFFF, detail: 0x3C6E8A)
    static let bucketPickle = PackageColors(body: 0x5F8A4A, label: 0xF2F3DC, detail: 0x38562B)

    static let sackFlour = PackageColors(body: 0xD9BF94, label: 0xFFF8E8, detail: 0xB5762F)
    static let sackRice = PackageColors(body: 0xE9E1CC, label: 0x3F7A5A, detail: 0xD9B24A)
    static let sackPotato = PackageColors(body: 0xB98A56, label: 0xF3E6CE, detail: 0x7A4E2A)
    static let sackSugar = PackageColors(body: 0x7D9FBF, label: 0xFFFFFF, detail: 0x35577A)

    static let noodleChicken = PackageColors(body: 0xE0A52E, label: 0xFFF4D6, detail: 0xB5472A)
    static let noodleBeef = PackageColors(body: 0xB5372A, label: 0xFBE7CF, detail: 0x6E1F18)
    static let noodleShrimp = PackageColors(body: 0xE58A6E, label: 0xFFF3EA, detail: 0xB04A3A)
    static let noodleVegetable = PackageColors(body: 0x6B9A4A, label: 0xF3F6DF, detail: 0x3F6A2C)

    static let crispsOriginal = PackageColors(body: 0xC4342B, label: 0xF8E3B0, detail: 0xE0AE3C)
    static let crispsOnion = PackageColors(body: 0x4E8F52, label: 0xF3F0D0, detail: 0x2C5C35)
    static let oats = PackageColors(body: 0x3F6C9C, label: 0xF6EAD0, detail: 0xC99A55)
    static let cocoa = PackageColors(body: 0x6A4230, label: 0xF0DDC0, detail: 0xA8432E)

    static let ketchup = PackageColors(body: 0xC4281F, label: 0xFBF1E2, detail: 0x7E1712)
    static let mayonnaise = PackageColors(body: 0xEBD994, label: 0x2F6DA3, detail: 0x2F6DA3)
    static let squeezeHoney = PackageColors(body: 0xE2A024, label: 0xFFF3CC, detail: 0x8C5512)
    static let squeezeMustard = PackageColors(body: 0xE3BC2C, label: 0x7A3A1E, detail: 0xC4472C)

    static let oliveTin = PackageColors(body: 0x5F7434, label: 0xF3EBCB, detail: 0x8A9A3A)
    static let sunflowerTin = PackageColors(body: 0xE0B32C, label: 0xFFF7DA, detail: 0xC27A1C)
    static let syrupTin = PackageColors(body: 0x2F6B4A, label: 0xF5E3B0, detail: 0xB8782A)
    static let chiliOilTin = PackageColors(body: 0xA8322A, label: 0xF9E4C8, detail: 0xD4632A)

    static let juiceApple = PackageColors(body: 0x7FB04A, label: 0xF8F8E2, detail: 0xC7432F)
    static let juiceOrange = PackageColors(body: 0xEE9A2E, label: 0xFFF6E0, detail: 0xD9661C)
    static let juiceBerry = PackageColors(body: 0x8A3F78, label: 0xF8E6F0, detail: 0x5A2350)
    static let juiceCream = PackageColors(body: 0x6FA3CC, label: 0xFFFDF2, detail: 0x3B6C98)

    static let stillWater = PackageColors(body: 0x8FC1DC, label: 0xF4FAFC, detail: 0x2F6FA3)
    static let sparklingWater = PackageColors(body: 0x7DBFA8, label: 0xF3FAF5, detail: 0x2F7A5E)
    static let fryingOil = PackageColors(body: 0xE6BE48, label: 0xFFF8DF, detail: 0xB5541F)
    static let jerrycanVinegar = PackageColors(body: 0xC9BE9C, label: 0xFBF8EE, detail: 0x7A3F5A)
}

/// Draws in the coordinates of the SVG symbols in `docs/mockups/core-screens.html`.
struct PackageDrawing: View {
    let art: PackageArt
    var isMissing = false
    var scale: CGFloat = 1

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            if isMissing {
                context.stroke(
                    outline, with: .color(Theme.ghost), style: StrokeStyle(lineWidth: 1.5, dash: [2.6, 2.2]))
            } else {
                draw(in: context)
            }
        }
        .frame(width: art.size.width * scale, height: art.size.height * scale)
        .accessibilityHidden(true)
    }

    // MARK: Filled

    private func draw(in context: GraphicsContext) {
        let body = Color(hex: art.colors.body)
        let label = Color(hex: art.colors.label)
        let detail = Color(hex: art.colors.detail)
        func fill(_ path: Path, _ color: Color) { context.fill(path, with: .color(color)) }

        switch art.drawing {
        case .tin:
            fill(box(0.5, 1, 17, 22.5, 1.6), Theme.metal)
            fill(box(0, 0, 18, 2.6, 1.2), Theme.metalEdge)
            fill(box(0, 21.6, 18, 2.4, 1.1), Theme.metalEdge)
            fill(box(0.5, 5, 17, 14.4), body)
            fill(circle(9, 12.2, 3.9), label)
            fill(box(2.4, 2.6, 1.8, 19), .white.opacity(0.28))

        case .jar:
            fill(box(1, 5, 18, 20, 4), body)
            fill(box(2, 0, 16, 5.4, 1.4), detail)
            fill(box(1, 11, 18, 8.6), label)
            fill(box(5, 14.4, 10, 1.8, 0.9), body)

        case .bottle:
            fill(box(5, 0, 5, 4.4, 1), detail)
            fill(bottle(neck: 5.3...9.7, body: 0.5...14.5, top: 4, bottom: 42), body)
            fill(box(0.5, 22, 14, 13), label)
            fill(box(3.5, 25.5, 8, 1.8, 0.9), body)
            fill(box(3.5, 29, 5, 1.8, 0.9), body)

        case .carton:
            fill(box(3, 0, 11, 4), detail)
            fill(polygon((3, 4), (14, 4), (17, 10), (17, 38), (0, 38), (0, 10)), body)
            fill(polygon((3, 4), (14, 4), (17, 10), (0, 10)), .black.opacity(0.14))
            fill(box(0, 17, 17, 11), label)
            fill(circle(8.5, 22.5, 3), detail)

        case .tallBox:
            fill(box(0, 0, 12, 42, 1.2), body)
            fill(corners(0, 0, 12, 3, top: 1.2), .black.opacity(0.16))
            fill(corners(0, 39, 12, 3, bottom: 1.2), .black.opacity(0.16))
            fill(box(2.2, 17, 7.6, 19, 1), label)
            for x in [4.2, 6, 7.8] { line(context, x, 17, 36, detail, 0.7) }
            fill(box(2.2, 8, 7.6, 4, 2), .white)

        case .flatBox:
            fill(box(0, 0, 34, 23, 1.5), body)
            fill(box(0, 14, 34, 9, 1.5), label)
            fill(box(6, 16.5, 13, 4, 1), detail)
            fill(box(4, 4, 14, 2.6, 1.3), .white)

        case .bag:
            fill(box(0, 0, 34, 34, 5), label)
            fill(circle(17, 18.5, 12.5), detail)
            fill(circle(12, 15, 1.4), body.opacity(0.5))
            fill(circle(21, 23, 1.8), body.opacity(0.5))
            fill(circle(22, 14.5, 1), body.opacity(0.5))
            fill(corners(0, 0, 34, 8, top: 5), body)

        case .tub:
            fill(tub, body)
            fill(box(0, 0, 28, 4.2, 1.6), detail)
            fill(polygon((2.2, 7.5), (25.8, 7.5), (24.9, 15), (3.1, 15)), label)
            fill(box(9, 10.3, 10, 1.8, 0.9), body)

        case .tube:
            fill(tube, body)
            fill(box(0, 0, 14, 3, 0.8), .black.opacity(0.16))
            fill(box(3.4, 32, 7.2, 6, 1.2), detail)
            fill(polygon((0.9, 10), (13.1, 10), (12.4, 22), (1.6, 22)), label)
            fill(circle(7, 16, 2.8), body)

        case .tray:
            for x in [7.5, 17.2, 26.8, 36.5] {
                fill(Path(ellipseIn: CGRect(x: x - 4.6, y: 1.5, width: 9.2, height: 13)), label)
            }
            fill(tray, body)
            for x in [12.3, 22, 31.7] { line(context, x, 8, 22, detail, 1.2) }
            fill(polygon((0, 8), (44, 8), (43.5, 10.6), (0.5, 10.6)), detail)

        case .parcel:
            fill(box(0, 0, 22, 28, 2.4), body)
            fill(corners(0, 0, 22, 5, top: 2.4), .black.opacity(0.14))
            fill(box(3.5, 10, 15, 10, 1.4), label)
            fill(box(6, 13, 10, 1.8, 0.9), detail)
            fill(box(6, 16.2, 6, 1.8, 0.9), detail)

        case .can:
            fill(box(2.5, 0, 9, 1.8, 0.8), Theme.metalEdge)
            fill(polygon((1.6, 1.4), (12.4, 1.4), (14, 4.2), (0, 4.2)), Theme.metal)
            fill(box(0, 4, 14, 21), body)
            fill(polygon((0, 25), (14, 25), (12.5, 28), (1.5, 28)), Theme.metal)
            fill(box(0, 11, 14, 7.5), label)
            fill(box(3, 13.85, 8, 1.8, 0.9), detail)
            fill(box(2.2, 4, 1.6, 21), .white.opacity(0.28))

        case .shaker:
            fill(box(0.5, 0, 11, 7, 1.6), detail)
            for x in [3.5, 6, 8.5] { fill(circle(x, 2.3, 0.75), .white.opacity(0.55)) }
            fill(box(0, 6.5, 12, 23.5, 2), body)
            fill(box(0, 6.5, 12, 1.4), .black.opacity(0.16))
            fill(box(0, 14, 12, 10), label)
            fill(circle(6, 19, 2.4), detail)

        case .pouch:
            fill(pouch(left: 0, right: 24, shoulder: 2, top: 0, seal: 4, bottom: 32, radius: 3), body)
            fill(box(2, 0, 20, 4, 1), .black.opacity(0.16))
            fill(box(2.6, 6, 18.8, 1, 0.5), detail)
            fill(box(4, 12, 16, 13, 2), label)
            fill(circle(12, 18.5, 3.3), detail)

        case .punnet:
            for (x, y, radius) in Self.berries { fill(circle(x, y, radius), body) }
            for (x, y, radius) in [(10.2, 5.5, 0.9), (23.2, 5.5, 0.9), (7, 2.9, 0.7)] {
                fill(circle(x, y, radius), .white.opacity(0.35))
            }
            fill(polygon((0, 9), (30, 9), (28, 20), (2, 20)), label)
            for x in [7.5, 15, 22.5] { line(context, x, 11.4, 20, detail, 0.9) }
            fill(box(0, 9, 30, 2.4, 0.8), detail)

        case .bar:
            fill(box(2, 0, 32, 12, 1), body)
            fill(box(0, 0.8, 3, 10.4, 0.6), detail)
            fill(box(33, 0.8, 3, 10.4, 0.6), detail)
            fill(box(11, 0, 14, 12), label)
            fill(box(13.5, 5.1, 9, 1.8, 0.9), body)

        case .loaf:
            fill(loaf(left: 1, right: 35, top: 1, bottom: 22, shoulder: 8), body)
            let crust = Path { path in
                path.move(to: CGPoint(x: 5, y: 5.5))
                path.addCurve(to: CGPoint(x: 18, y: 2.5), control1: CGPoint(x: 8, y: 3.5), control2: CGPoint(x: 12, y: 2.5))
                path.addCurve(to: CGPoint(x: 31, y: 5.5), control1: CGPoint(x: 24, y: 2.5), control2: CGPoint(x: 28, y: 3.5))
            }
            context.stroke(crust, with: .color(.white.opacity(0.3)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            for (x, y, top) in [(8.5, 8.5, 4.5), (15.5, 7.5, 3), (22.5, 8, 4)] {
                let score = Path { path in
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x + 3, y: top))
                }
                context.stroke(score, with: .color(detail), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            }
            fill(box(11, 13, 14, 6, 1), label)

        case .wedge:
            fill(polygon((0, 18), (30, 18), (30, 3)), body)
            fill(polygon((27.5, 4.25), (30, 3), (30, 18), (27.5, 18)), detail)
            for (x, y, radius) in [(20, 13.2, 2), (24.3, 9.3, 1.4), (13.5, 15.6, 1.1)] {
                fill(circle(x, y, radius), label)
            }

        case .net:
            let produce = Path { path in
                for (x, y) in [(13, 13.5), (7.5, 23.5), (18.5, 23.5)] { path.addPath(circle(x, y, 6.5)) }
            }
            fill(produce, body)
            var mesh = context
            mesh.clip(to: produce)
            let strands = Path { path in
                for offset: CGFloat in [-18, -10, -2, 6] {
                    path.move(to: CGPoint(x: offset, y: 0))
                    path.addLine(to: CGPoint(x: offset + 32, y: 32))
                }
                for offset: CGFloat in [44, 36, 28, 20] {
                    path.move(to: CGPoint(x: offset, y: 0))
                    path.addLine(to: CGPoint(x: offset - 32, y: 32))
                }
            }
            mesh.stroke(strands, with: .color(detail), lineWidth: 0.8)
            fill(polygon((11.5, 0), (14.5, 0), (13.8, 7.4), (12.2, 7.4)), detail)
            fill(box(15, 4.5, 7, 5, 1), label)

        case .block:
            fill(box(0, 0, 34, 18, 2), detail)
            fill(box(2, 2, 30, 14, 1.2), body)
            fill(polygon((8, 2), (12, 2), (6, 16), (2, 16)), .white.opacity(0.35))
            fill(polygon((14, 2), (15.6, 2), (9.6, 16), (8, 16)), .white.opacity(0.35))
            fill(polygon((19, 2), (32, 2), (32, 13)), label)

        case .pack:
            fill(pack(left: 0, right: 32, top: 0, bottom: 28, radius: 3, fold: 8), detail)
            fill(box(3, 10, 26, 15, 2), label)
            fill(circle(22, 17.5, 5.8), body)
            fill(circle(16.9, 17.5, 5.8), .black.opacity(0.16))
            fill(circle(16, 17.5, 5.8), body)
            fill(circle(10.9, 17.5, 5.8), .black.opacity(0.16))
            fill(circle(10, 17.5, 5.8), body)
            fill(box(4, 3.8, 13, 2.4, 1.2), label)
            fill(polygon((24, 0), (32, 8), (24, 8)), label)
            fill(polygon((24, 8), (32, 8), (24, 10)), .black.opacity(0.16))

        case .cone:
            let wrapper = polygon((1, 12), (17, 12), (10.2, 38), (7.8, 38))
            fill(wrapper, body)
            var waffle = context
            waffle.clip(to: wrapper)
            let grid = Path { path in
                for y: CGFloat in [2, 9, 16, 23, 30] {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: 18, y: y + 14))
                    path.move(to: CGPoint(x: 18, y: y))
                    path.addLine(to: CGPoint(x: 0, y: y + 14))
                }
            }
            waffle.stroke(grid, with: .color(detail), lineWidth: 0.8)
            fill(dome(left: 1, right: 17, top: 0, bottom: 11.5), label)
            fill(circle(5.8, 5.2, 1.3), .white.opacity(0.4))
            fill(box(0, 10.5, 18, 3.4, 1.4), detail)

        case .jug:
            var plastic = jug(left: 0, right: 26, top: 3, bottom: 36, neck: 5...13)
            plastic.addPath(box(17.5, 11.5, 4.5, 9, 2.2))  // The hole behind the handle
            context.fill(plastic, with: .color(body), style: FillStyle(eoFill: true))
            fill(box(4, 0, 10, 4.4, 1.2), detail)
            fill(box(0, 23, 26, 8), label)
            fill(box(4, 26.1, 11, 1.8, 0.9), detail)
            fill(box(2.6, 13, 1.8, 8, 0.9), .white.opacity(0.5))
        case .bunch:
            let fingers = [
                curves((23, 4), [21, 9, 13, 12, 2, 10.5], [1.5, 13.5], [13, 18, 24, 14, 27, 4]),
                curves((24, 4), [22, 12, 15, 16.5, 5, 18], [5.5, 21], [18, 22.5, 27, 15, 28, 4]),
                curves((25, 4), [25, 12, 21, 19, 13, 23], [14.5, 26], [26, 24.5, 32, 15, 29.5, 4]),
            ]
            for finger in fingers { fill(finger, body) }
            let folds = [
                curves((24.6, 8.3), [22, 13.5, 15.5, 17.3, 8, 18.4], closed: false),
                curves((25.8, 8.3), [25, 13.8, 21, 19.5, 15.5, 22.6], closed: false),
            ]
            for fold in folds { context.stroke(fold, with: .color(.black.opacity(0.2)), lineWidth: 0.9) }
            fill(polygon((2.6, 10.6), (0, 10.8), (0, 13), (2.2, 13.8)), detail)
            fill(polygon((5.8, 17.9), (3.4, 18.6), (3.8, 20.9), (6.3, 21.1)), detail)
            fill(polygon((13.7, 22.6), (11.6, 24), (12.8, 26), (15.2, 25.9)), detail)
            fill(polygon((23.6, 0), (28.4, 0), (29.5, 4.5), (23, 4.5)), detail)
            fill(polygon((22.8, 4.5), (29.6, 4.5), (29.9, 8.3), (21, 8.3)), label)

        case .fruit:
            fill(curves((10.5, 7), [11.5, 2.5, 14.5, 0.5, 19, 0.5], [18.5, 5, 15.5, 7.5, 10.5, 7]), label)
            let flesh = curves(
                (10.5, 7.5), [5.5, 4.5, 0, 7.5, 0, 14], [0, 19.5, 3.5, 24, 7, 24], [8.5, 24, 9.3, 23.4, 10.5, 23.4],
                [11.7, 23.4, 12.5, 24, 14, 24], [17.5, 24, 21, 19.5, 21, 14], [21, 7.5, 15.5, 4.5, 10.5, 7.5])
            fill(flesh, body)
            let stem = curves((10.5, 9.5), [10.5, 6.5, 9.8, 4.5, 8.2, 2.8], closed: false)
            context.stroke(stem, with: .color(detail), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            let shine = curves((3, 14.5), [3, 11.8, 4.2, 10, 6, 9.3], closed: false)
            context.stroke(
                shine, with: .color(.white.opacity(0.4)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))

        case .head:
            fill(circle(15, 11.5, 11.5), body)
            let veins = Path { path in
                path.addPath(curves((15, 23), [15, 6], closed: false))
                path.addPath(curves((15, 18), [12, 17, 9.5, 14.5, 8.5, 11], closed: false))
                path.addPath(curves((15, 18), [18, 17, 20.5, 14.5, 21.5, 11], closed: false))
                path.addPath(curves((15, 12), [13, 11.2, 11.5, 9.5, 11, 7], closed: false))
                path.addPath(curves((15, 12), [17, 11.2, 18.5, 9.5, 19, 7], closed: false))
            }
            context.stroke(veins, with: .color(label), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            let leftLeaf = curves(
                (1, 9), [-1.5, 17, 3, 24, 15, 24], [13, 17, 8, 15, 5.5, 14], [4, 12.5, 3, 11, 1, 9])
            let rightLeaf = curves(
                (29, 9), [31.5, 17, 27, 24, 15, 24], [17, 17, 22, 15, 24.5, 14], [26, 12.5, 27, 11, 29, 9])
            fill(leftLeaf, detail)
            fill(rightLeaf, detail)
            let edges = Path { path in
                path.addPath(curves((3, 14), [4.5, 18, 8, 21, 12, 22.3], closed: false))
                path.addPath(curves((27, 14), [25.5, 18, 22, 21, 18, 22.3], closed: false))
            }
            context.stroke(edges, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, lineCap: .round))

        case .clamshell:
            fill(polygon((4, 0), (32, 0), (35, 11), (1, 11)), detail)
            fill(polygon((1, 12), (35, 12), (32, 24), (4, 24)), detail)
            for (x, y, radius) in [(8, 8, 3.5), (13.5, 6.5, 4), (22, 6.7, 4), (28, 8, 3.5)] {
                fill(circle(x, y, radius), body)
            }
            fill(polygon((4, 9), (32, 9), (29.5, 22), (6.5, 22)), body)
            fill(polygon((5.5, 2), (9, 2), (6.5, 10), (3.2, 10)), .white.opacity(0.28))
            fill(polygon((3.5, 14), (7, 14), (8.5, 22), (5.5, 22)), .white.opacity(0.28))
            fill(box(12, 0, 12, 24), label)
            fill(box(0, 10.2, 36, 2.4, 1), .black.opacity(0.16))
            fill(circle(18, 17.5, 2.8), body)

        case .sausage:
            let string = curves(
                (5.5, 7.5), [1.5, 3, 0.7, 5, 0.7, 7.5], [0.7, 10, 1.5, 12, 5.5, 7.5], closed: false)
            context.stroke(string, with: .color(detail), lineWidth: 1.2)
            fill(polygon((5, 5), (9, 3.5), (9, 11.5), (5, 10)), body)
            fill(box(7, 1, 35, 13, 6.5), body)
            fill(box(5, 4.3, 2.2, 6.4, 0.9), detail)
            for x in [14.5, 36] { line(context, x, 1, 14, detail, 1) }
            fill(box(18.5, 1, 13.5, 13), label)
            fill(box(21, 6.6, 8.5, 1.8, 0.9), body)
            fill(box(11, 3, 28, 1.5, 0.75), .white.opacity(0.28))
        case .wine:
            fill(bottle(neck: 4.2...7.8, body: 0.5...11.5, top: 3, bottom: 44, shoulder: 12...17.5), body)
            fill(box(3.8, 0, 4.4, 10, 0.9), detail)
            fill(box(3.8, 7.8, 4.4, 1), .white.opacity(0.35))
            fill(box(2, 18, 1.4, 23, 0.7), .white.opacity(0.22))
            fill(box(0.5, 24, 11, 13), label)
            fill(box(2.5, 26.5, 7, 1.6, 0.8), body)
            fill(circle(6, 32.5, 2), detail)

        case .beer:
            fill(bottle(neck: 4.6...9.4, body: 0.5...13.5, top: 2, bottom: 31, shoulder: 8...14), body)
            fill(box(3.4, 0, 7.2, 3, 0.9), detail)
            fill(box(3.4, 2, 7.2, 1), .black.opacity(0.2))
            fill(box(2, 14.5, 1.5, 14, 0.75), .white.opacity(0.22))
            fill(box(0.5, 17, 13, 9), label)
            fill(circle(7, 21.5, 2.8), detail)

        case .crate:
            for x: CGFloat in [6, 14, 22, 30] {
                fill(box(x - 1.8, 1.5, 3.6, 10), detail)
                fill(circle(x, 10.5, 3.6), detail)
                fill(box(x - 2.6, 0, 5.2, 2.8, 0.8), Theme.metalEdge)
            }
            fill(box(0, 11, 36, 19, 2), body)
            fill(corners(0, 11, 36, 2.4, top: 2), .black.opacity(0.14))
            fill(box(12, 15, 12, 3, 1.5), .black.opacity(0.32))
            fill(box(4, 20.5, 28, 6.5, 1), label)
            fill(box(9, 22.85, 18, 1.8, 0.9), body)
        case .multipack:
            for x: CGFloat in [0.5, 14, 27.5] {
                fill(polygon((x + 0.6, 2), (x + 11.4, 2), (x + 10, 20), (x + 2, 20)), label)
                fill(polygon((x + 1.6, 15), (x + 10.4, 15), (x + 10.3, 16.4), (x + 1.7, 16.4)), .black.opacity(0.14))
                fill(box(x, 0, 12, 3, 1), detail)
            }
            fill(box(0, 5, 40, 10, 1), body)
            fill(box(12, 7.5, 16, 5, 2.5), label)
            fill(box(15.5, 9.1, 9, 1.8, 0.9), detail)

        case .portion:
            fill(polygon((2.5, 0), (13.5, 0), (16, 4), (16, 13), (0, 13), (0, 4)), body)
            fill(polygon((2.5, 0), (13.5, 0), (16, 4), (0, 4)), .white.opacity(0.35))
            fill(polygon((0, 4), (4, 8.5), (0, 13)), .black.opacity(0.16))
            fill(polygon((16, 4), (12, 8.5), (16, 13)), .black.opacity(0.16))
            fill(circle(8, 8.5, 3), label)
            fill(circle(8, 8.5, 1.5), detail)

        case .foil:
            fill(polygon((4, 0), (36, 0), (39, 7), (1, 7)), body)
            fill(polygon((12, 1.5), (28, 1.5), (29, 5.5), (11, 5.5)), label)
            fill(box(15, 2.7, 10, 1.6, 0.8), detail)
            fill(polygon((1.5, 8), (38.5, 8), (35.5, 18), (4.5, 18)), Theme.metal)
            for x: CGFloat in [8, 14, 20, 26, 32] { line(context, x, 9, 18, Theme.metalEdge, 1) }
            fill(box(0, 6.6, 40, 2.6, 1.2), Theme.metalEdge)

        case .babyjar:
            fill(box(0, 3, 18, 14, 4), body)
            fill(box(0.5, 0, 17, 4.8, 1.4), detail)
            fill(box(0.5, 3.4, 17, 1.4, 0.7), .black.opacity(0.16))
            fill(box(0, 7, 18, 7), label)
            fill(circle(9, 10.5, 2.3), body)
        case .bucket:
            context.stroke(
                bucketHandle(left: 3, right: 25, y: 8.5, control: -6), with: .color(Theme.metalEdge), lineWidth: 1.5)
            fill(polygon((1.5, 9), (26.5, 9), (24, 30), (4, 30)), body)
            fill(polygon((2.2, 15), (25.8, 15), (24.6, 25), (3.4, 25)), label)
            fill(circle(14, 20, 3), body)
            fill(box(0, 7, 28, 4, 1.4), detail)

        case .sack:
            fill(sack, body)
            fill(box(1.5, 0, 27, 7, 0.8), body)
            fill(box(1.5, 0, 27, 7, 0.8), .black.opacity(0.16))
            let stitches = Path { path in
                path.move(to: CGPoint(x: 3.5, y: 3.5))
                path.addLine(to: CGPoint(x: 26.5, y: 3.5))
            }
            context.stroke(
                stitches, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.1, dash: [2.2, 1.4]))
            fill(box(6, 14, 18, 17, 1.5), label)
            fill(circle(15, 20.5, 3.6), detail)
            fill(box(10, 26.4, 10, 1.8, 0.9), detail)

        case .cup:
            let peel = Path { path in
                path.move(to: CGPoint(x: 10, y: 4.8))
                path.addQuadCurve(to: CGPoint(x: 18.5, y: 0), control: CGPoint(x: 16, y: 4))
                path.addQuadCurve(to: CGPoint(x: 21, y: 4.8), control: CGPoint(x: 23, y: 1.5))
                path.closeSubpath()
            }
            fill(peel, Theme.metal)
            fill(polygon((1.2, 6), (20.8, 6), (18, 32), (4, 32)), body)
            fill(polygon((2, 13.5), (20, 13.5), (18.9, 24), (3.1, 24)), label)
            let noodles = Path { path in
                for y: CGFloat in [17.3, 20.7] {
                    path.move(to: CGPoint(x: 6.5, y: y))
                    path.addQuadCurve(to: CGPoint(x: 9.5, y: y), control: CGPoint(x: 8, y: y - 2))
                    path.addQuadCurve(to: CGPoint(x: 12.5, y: y), control: CGPoint(x: 11, y: y + 2))
                    path.addQuadCurve(to: CGPoint(x: 15.5, y: y), control: CGPoint(x: 14, y: y - 2))
                }
            }
            context.stroke(noodles, with: .color(detail), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            fill(box(0, 4.5, 22, 3, 1.2), detail)

        case .canister:
            fill(box(0.7, 3, 14.6, 35), body)
            fill(box(0, 37.6, 16, 2.4, 1), Theme.metalEdge)
            fill(box(0.7, 13, 14.6, 16), label)
            fill(Path(ellipseIn: CGRect(x: 3.4, y: 17.8, width: 9.2, height: 6.4)), detail)
            fill(box(2.6, 4, 1.8, 33.6), .white.opacity(0.28))
            fill(box(0, 0, 16, 4.6, 1.4), detail)
            fill(box(0, 3.4, 16, 1.2, 0.6), .black.opacity(0.16))

        case .squeeze:
            fill(box(3, 29, 12, 7, 1.4), detail)
            fill(box(3, 30, 12, 1.2), .black.opacity(0.16))
            fill(squeeze, body)
            fill(box(3.5, 8, 11, 13, 3), label)
            fill(circle(9, 14.5, 2.8), body)
            fill(box(2.2, 3, 1.5, 4, 0.75), .white.opacity(0.35))

        case .oiltin:
            fill(box(13.5, 0, 6, 4, 1), detail)
            fill(box(0, 5, 22, 27.5), body)
            fill(box(0, 3.4, 22, 2.6, 1), Theme.metalEdge)
            fill(box(0, 31.6, 22, 2.4, 1), Theme.metalEdge)
            fill(box(3.5, 10.5, 15, 16.5, 1.5), label)
            fill(polygon((11, 13.2), (13.7, 18.8), (8.3, 18.8)), detail)
            fill(circle(11, 20.2, 3), detail)
            fill(box(1.2, 6, 1.5, 25.6), .white.opacity(0.28))

        case .juicebox:
            context.stroke(straw(from: 9), with: .color(detail), lineWidth: 1.8)
            fill(box(0, 8, 18, 22, 1), body)
            fill(box(0, 8, 18, 2.6, 1), .black.opacity(0.14))
            fill(box(0, 14.5, 18, 11), label)
            fill(circle(9, 20, 3.3), detail)

        case .jerrycan:
            let handle = Path { path in
                path.move(to: CGPoint(x: 11, y: 7.5))
                path.addLine(to: CGPoint(x: 20, y: 7.5))
                path.addQuadCurve(to: CGPoint(x: 24.5, y: 12), control: CGPoint(x: 24.5, y: 7.5))
                path.addLine(to: CGPoint(x: 24.5, y: 20))
            }
            context.stroke(handle, with: .color(body), lineWidth: 3)
            fill(jerrycan, body)
            fill(box(5.5, 0, 8, 4.4, 1), detail)
            fill(box(0, 24, 28, 11), label)
            fill(box(7, 27, 14, 1.8, 0.9), detail)
            fill(box(7, 30.5, 9, 1.8, 0.9), detail)
            fill(box(2, 19, 1.6, 19, 0.8), .white.opacity(0.35))
        }
    }

    private static let berries: [(CGFloat, CGFloat, CGFloat)] = [
        (8, 4.2, 3.1), (20.5, 4, 3.1), (4.5, 7.8, 3.6), (11.5, 7, 3.8), (17.5, 7.6, 3.6), (24.5, 7, 3.8),
    ]

    // MARK: Outlines

    private var outline: Path {
        let size = art.size
        return switch art.drawing {
        case .bottle: bottle(neck: 5.5...9.5, body: 1...14, top: 1, bottom: 41)
        case .carton: polygon((3.5, 1), (13.5, 1), (13.5, 4.5), (16, 10), (16, 37), (1, 37), (1, 10), (3.5, 4.5))
        case .jar: box(1.75, 1, 16.5, 23, 3.5)
        case .tub: polygon((1, 1), (27, 1), (25, 19), (3, 19))
        case .tube: polygon((1, 1), (13, 1), (11.5, 32), (10, 37), (4, 37), (2.5, 32))
        case .tray: polygon((1, 6), (43, 6), (40.5, 21), (3.5, 21))
        case .pouch: pouch(left: 1, right: 23, shoulder: 2, top: 1, seal: 4.2, bottom: 31, radius: 2)
        case .punnet: polygon((1, 9), (29, 9), (27.2, 19), (2.8, 19))
        case .loaf: loaf(left: 2, right: 34, top: 2, bottom: 21, shoulder: 7)
        case .wedge: polygon((2, 17), (29, 17), (29, 4.6))
        case .net:
            polygon(
                (11, 1), (15, 1), (15, 7), (20, 9.5), (21, 16), (24.5, 20), (24, 27), (20, 29), (6, 29), (2, 27),
                (1.5, 20), (5, 16), (6, 9.5), (11, 7))
        case .pack: pack(left: 1, right: 31, top: 1, bottom: 27, radius: 2, fold: 7.6)
        case .cone:
            Path { path in
                path.addPath(dome(left: 1, right: 17, top: 1, bottom: 12))
                path.addLine(to: CGPoint(x: 10.2, y: 37))
                path.addLine(to: CGPoint(x: 7.8, y: 37))
                path.closeSubpath()
            }
        case .jug: jug(left: 1, right: 25, top: 1, bottom: 35, neck: 5...13)
        case .bunch:
            curves(
                (24, 1), [28, 1], [29, 4], [31, 14, 26, 23.5, 14.5, 25], [12.5, 23], [15, 21],
                [11, 21.5, 8, 21, 4.5, 20], [4.5, 18], [8, 16], [5.5, 15.5, 3.5, 14.5, 1, 13], [1.5, 11],
                [13, 12, 21, 9, 23.5, 4])
        case .fruit:
            curves(
                (10.5, 7.5), [12, 3.5, 14.5, 1.5, 18, 1.5], [17.5, 4.5, 16.5, 6, 15, 7], [18, 8, 20, 10.5, 20, 14],
                [20, 19, 17, 23, 14, 23], [12.5, 23, 11.7, 22.4, 10.5, 22.4], [9.3, 22.4, 8.5, 23, 7, 23],
                [4, 23, 1, 19, 1, 14], [1, 8.5, 5.5, 5, 10.5, 7.5])
        case .head:
            curves(
                (3.8, 10), [4.8, 4.8, 9.4, 1, 15, 1], [20.6, 1, 25.2, 4.8, 26.2, 10], [28.5, 10.5],
                [30, 18, 26, 23, 15, 23], [4, 23, 0, 18, 1.5, 10.5])
        case .clamshell: polygon((4.8, 1), (31.2, 1), (34, 11.5), (31.2, 23), (4.8, 23), (2, 11.5))
        case .sausage:
            curves(
                (1, 4.5), [7, 6], [8, 3.5, 10, 2, 13, 2], [35, 2], [43, 2, 43, 13, 35, 13], [13, 13],
                [10, 13, 8, 11.5, 7, 9], [1, 10.5])
        case .wine: bottle(neck: 4.5...7.5, body: 1...11, top: 1, bottom: 43, shoulder: 12...17.5)
        case .beer: bottle(neck: 4.5...9.5, body: 1...13, top: 1, bottom: 30, shoulder: 8...14)
        case .crate:
            polygon((4, 1), (32, 1), (32, 11), (35, 11), (35, 29), (1, 29), (1, 11), (4, 11))
        case .multipack: polygon((1, 1), (39, 1), (39, 15), (37, 19), (3, 19), (1, 15))
        case .foil: polygon((4.5, 1), (35.5, 1), (39, 7.5), (35, 17), (5, 17), (1, 7.5))
        case .portion: polygon((3, 1), (13, 1), (15, 4.3), (15, 12), (1, 12), (1, 4.3))
        case .babyjar: box(1, 1, 16, 15, 3)
        case .bucket:
            Path { path in
                path.addPath(bucketHandle(left: 4, right: 24, y: 8, control: -5))
                path.addPath(
                    polygon((1, 8), (27, 8), (27, 11), (26, 11), (23.5, 29), (4.5, 29), (2, 11), (1, 11)))
            }
        case .sack: sackOutline
        case .cup: polygon((1, 5), (21, 5), (21, 7.5), (17.2, 31), (4.8, 31), (1, 7.5))
        case .squeeze: squeezeOutline
        case .oiltin: polygon((1, 4), (14, 4), (14, 1), (19, 1), (19, 4), (21, 4), (21, 33), (1, 33))
        case .juicebox:
            Path { path in
                path.addPath(straw(from: 8))
                path.addPath(polygon((1, 8), (17, 8), (17, 29), (1, 29)))
            }
        case .jerrycan: jerrycanOutline
        case .tin, .can, .tallBox, .flatBox, .bag, .shaker, .bar, .block, .canister, .parcel:
            box(1, 1, size.width - 2, size.height - 2, art.drawing == .bag ? 4.5 : 2)
        }
    }

    // MARK: Paths

    private var tub: Path {
        Path { path in
            path.move(to: CGPoint(x: 1.4, y: 3))
            path.addLine(to: CGPoint(x: 26.6, y: 3))
            path.addLine(to: CGPoint(x: 24.7, y: 18.2))
            path.addQuadCurve(to: CGPoint(x: 22.7, y: 20), control: CGPoint(x: 24.5, y: 20))
            path.addLine(to: CGPoint(x: 5.3, y: 20))
            path.addQuadCurve(to: CGPoint(x: 3.3, y: 18.2), control: CGPoint(x: 3.5, y: 20))
            path.closeSubpath()
        }
    }

    private var tube: Path { polygon((0, 0.6), (14, 0.6), (12, 29), (10, 33), (4, 33), (2, 29)) }

    private var tray: Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 8))
            path.addLine(to: CGPoint(x: 44, y: 8))
            path.addLine(to: CGPoint(x: 41.6, y: 20.2))
            path.addQuadCurve(to: CGPoint(x: 39.5, y: 22), control: CGPoint(x: 41.2, y: 22))
            path.addLine(to: CGPoint(x: 4.5, y: 22))
            path.addQuadCurve(to: CGPoint(x: 2.4, y: 20.2), control: CGPoint(x: 2.8, y: 22))
            path.closeSubpath()
        }
    }

    /// Stand-up pouch: a flat seal on top, sides that bulge out towards the bottom.
    private func pouch(
        left: CGFloat, right: CGFloat, shoulder: CGFloat, top: CGFloat, seal: CGFloat, bottom: CGFloat,
        radius: CGFloat
    ) -> Path {
        Path { path in
            let middle = seal + 10
            path.move(to: CGPoint(x: left + shoulder, y: top))
            path.addLine(to: CGPoint(x: right - shoulder, y: top))
            path.addLine(to: CGPoint(x: right - shoulder, y: seal))
            path.addQuadCurve(
                to: CGPoint(x: right, y: bottom - radius), control: CGPoint(x: right, y: middle))
            path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom), control: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: left + radius, y: bottom))
            path.addQuadCurve(to: CGPoint(x: left, y: bottom - radius), control: CGPoint(x: left, y: bottom))
            path.addQuadCurve(to: CGPoint(x: left + shoulder, y: seal), control: CGPoint(x: left, y: middle))
            path.closeSubpath()
        }
    }

    /// A domed loaf: straight sides, a rounded top.
    private func loaf(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat, shoulder: CGFloat) -> Path {
        Path { path in
            let middle = (left + right) / 2
            let side = top + shoulder
            path.move(to: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: left, y: side))
            path.addCurve(
                to: CGPoint(x: middle, y: top), control1: CGPoint(x: left, y: side - shoulder * 0.75),
                control2: CGPoint(x: left + 4, y: top))
            path.addCurve(
                to: CGPoint(x: right, y: side), control1: CGPoint(x: right - 4, y: top),
                control2: CGPoint(x: right, y: side - shoulder * 0.75))
            path.addLine(to: CGPoint(x: right, y: bottom))
            path.closeSubpath()
        }
    }

    private func bottle(
        neck: ClosedRange<CGFloat>, body: ClosedRange<CGFloat>, top: CGFloat, bottom: CGFloat,
        shoulder: ClosedRange<CGFloat> = 11.4...19.6
    ) -> Path {
        Path { path in
            path.move(to: CGPoint(x: neck.lowerBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: shoulder.lowerBound))
            path.addCurve(
                to: CGPoint(x: body.upperBound, y: shoulder.upperBound),
                control1: CGPoint(x: neck.upperBound, y: shoulder.lowerBound + 2.6),
                control2: CGPoint(x: body.upperBound, y: shoulder.upperBound - 4.6))
            path.addLine(to: CGPoint(x: body.upperBound, y: bottom - 3))
            path.addQuadCurve(
                to: CGPoint(x: body.upperBound - 3, y: bottom), control: CGPoint(x: body.upperBound, y: bottom))
            path.addLine(to: CGPoint(x: body.lowerBound + 3, y: bottom))
            path.addQuadCurve(
                to: CGPoint(x: body.lowerBound, y: bottom - 3), control: CGPoint(x: body.lowerBound, y: bottom))
            path.addLine(to: CGPoint(x: body.lowerBound, y: shoulder.upperBound))
            path.addCurve(
                to: CGPoint(x: neck.lowerBound, y: shoulder.lowerBound),
                control1: CGPoint(x: body.lowerBound, y: shoulder.upperBound - 4.6),
                control2: CGPoint(x: neck.lowerBound, y: shoulder.lowerBound + 2.6))
            path.closeSubpath()
        }
    }

    private func box(
        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat = 0
    ) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius)
    }

    private func corners(
        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, top: CGFloat = 0, bottom: CGFloat = 0
    ) -> Path {
        Path(
            roundedRect: CGRect(x: x, y: y, width: width, height: height),
            cornerRadii: RectangleCornerRadii(
                topLeading: top, bottomLeading: bottom, bottomTrailing: bottom, topTrailing: top))
    }

    private func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
    }

    private func polygon(_ points: (CGFloat, CGFloat)...) -> Path {
        Path { path in
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        }
    }

    private func line(
        _ context: GraphicsContext, _ x: CGFloat, _ from: CGFloat, _ to: CGFloat, _ color: Color, _ width: CGFloat
    ) {
        let path = Path { path in
            path.move(to: CGPoint(x: x, y: from))
            path.addLine(to: CGPoint(x: x, y: to))
        }
        context.stroke(path, with: .color(color), lineWidth: width)
    }

    /// A flat pack whose film is peeled back at the top right corner.
    private func pack(
        left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat, radius: CGFloat, fold: CGFloat
    ) -> Path {
        Path { path in
            path.move(to: CGPoint(x: left + radius, y: top))
            path.addLine(to: CGPoint(x: right - fold, y: top))
            path.addLine(to: CGPoint(x: right, y: top + fold))
            path.addLine(to: CGPoint(x: right, y: bottom - radius))
            path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom), control: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: left + radius, y: bottom))
            path.addQuadCurve(to: CGPoint(x: left, y: bottom - radius), control: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: left, y: top + radius))
            path.addQuadCurve(to: CGPoint(x: left + radius, y: top), control: CGPoint(x: left, y: top))
            path.closeSubpath()
        }
    }

    /// The top of an ice cream cone. Left open at the bottom, for the outline.
    private func dome(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) -> Path {
        Path { path in
            let middle = (left + right) / 2
            path.move(to: CGPoint(x: left, y: bottom))
            path.addCurve(
                to: CGPoint(x: middle, y: top), control1: CGPoint(x: left, y: top + 4),
                control2: CGPoint(x: left + 3.5, y: top))
            path.addCurve(
                to: CGPoint(x: right, y: bottom), control1: CGPoint(x: right - 3.5, y: top),
                control2: CGPoint(x: right, y: top + 4))
        }
    }

    /// A wide milk jug, without the hole behind its handle.
    private func jug(
        left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat, neck: ClosedRange<CGFloat>
    ) -> Path {
        Path { path in
            path.move(to: CGPoint(x: neck.lowerBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: 6.5))
            path.addLine(to: CGPoint(x: right - 5, y: 7.5))
            path.addQuadCurve(to: CGPoint(x: right, y: 13), control: CGPoint(x: right, y: 8))
            path.addLine(to: CGPoint(x: right, y: bottom - 3))
            path.addQuadCurve(to: CGPoint(x: right - 3, y: bottom), control: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: left + 3, y: bottom))
            path.addQuadCurve(to: CGPoint(x: left, y: bottom - 3), control: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: left, y: 14))
            path.addQuadCurve(to: CGPoint(x: neck.lowerBound, y: 6.5), control: CGPoint(x: left, y: 9))
            path.closeSubpath()
        }
    }

    /// Each step is a line to a point (two numbers), or a curve with its two control points first (six).
    private func curves(_ start: (CGFloat, CGFloat), _ steps: [CGFloat]..., closed: Bool = true) -> Path {
        Path { path in
            path.move(to: CGPoint(x: start.0, y: start.1))
            for step in steps {
                if step.count == 6 {
                    path.addCurve(
                        to: CGPoint(x: step[4], y: step[5]), control1: CGPoint(x: step[0], y: step[1]),
                        control2: CGPoint(x: step[2], y: step[3]))
                } else {
                    path.addLine(to: CGPoint(x: step[0], y: step[1]))
                }
            }
            if closed { path.closeSubpath() }
        }
    }

    private var sack: Path {
        Path { path in
            path.move(to: CGPoint(x: 2, y: 5))
            path.addLine(to: CGPoint(x: 28, y: 5))
            path.addQuadCurve(to: CGPoint(x: 29, y: 37), control: CGPoint(x: 30, y: 22))
            path.addQuadCurve(to: CGPoint(x: 26, y: 40), control: CGPoint(x: 29, y: 40))
            path.addLine(to: CGPoint(x: 4, y: 40))
            path.addQuadCurve(to: CGPoint(x: 1, y: 37), control: CGPoint(x: 1, y: 40))
            path.addQuadCurve(to: CGPoint(x: 2, y: 5), control: CGPoint(x: 0, y: 22))
            path.closeSubpath()
        }
    }

    private var sackOutline: Path {
        Path { path in
            path.move(to: CGPoint(x: 2.5, y: 1))
            path.addLine(to: CGPoint(x: 27.5, y: 1))
            path.addLine(to: CGPoint(x: 27.5, y: 7))
            path.addQuadCurve(to: CGPoint(x: 28, y: 36), control: CGPoint(x: 29, y: 22))
            path.addQuadCurve(to: CGPoint(x: 25, y: 39), control: CGPoint(x: 28, y: 39))
            path.addLine(to: CGPoint(x: 5, y: 39))
            path.addQuadCurve(to: CGPoint(x: 2, y: 36), control: CGPoint(x: 2, y: 39))
            path.addQuadCurve(to: CGPoint(x: 2.5, y: 7), control: CGPoint(x: 1, y: 22))
            path.closeSubpath()
        }
    }

    /// Stands upside down, on its cap.
    private var squeeze: Path {
        Path { path in
            path.move(to: CGPoint(x: 4, y: 0))
            path.addLine(to: CGPoint(x: 14, y: 0))
            path.addQuadCurve(to: CGPoint(x: 18, y: 4), control: CGPoint(x: 18, y: 0))
            path.addLine(to: CGPoint(x: 16.5, y: 25))
            path.addQuadCurve(to: CGPoint(x: 12.5, y: 30), control: CGPoint(x: 16, y: 30))
            path.addLine(to: CGPoint(x: 5.5, y: 30))
            path.addQuadCurve(to: CGPoint(x: 1.5, y: 25), control: CGPoint(x: 2, y: 30))
            path.addLine(to: CGPoint(x: 0, y: 4))
            path.addQuadCurve(to: CGPoint(x: 4, y: 0), control: CGPoint(x: 0, y: 0))
            path.closeSubpath()
        }
    }

    private var squeezeOutline: Path {
        Path { path in
            path.move(to: CGPoint(x: 4, y: 1))
            path.addLine(to: CGPoint(x: 14, y: 1))
            path.addQuadCurve(to: CGPoint(x: 17, y: 4), control: CGPoint(x: 17, y: 1))
            path.addLine(to: CGPoint(x: 15.5, y: 25))
            path.addQuadCurve(to: CGPoint(x: 14, y: 29), control: CGPoint(x: 15, y: 29))
            path.addLine(to: CGPoint(x: 14, y: 35))
            path.addLine(to: CGPoint(x: 4, y: 35))
            path.addLine(to: CGPoint(x: 4, y: 29))
            path.addQuadCurve(to: CGPoint(x: 2.5, y: 25), control: CGPoint(x: 3, y: 29))
            path.addLine(to: CGPoint(x: 1, y: 4))
            path.addQuadCurve(to: CGPoint(x: 4, y: 1), control: CGPoint(x: 1, y: 1))
            path.closeSubpath()
        }
    }

    private var jerrycan: Path {
        Path { path in
            path.move(to: CGPoint(x: 6, y: 3.5))
            path.addLine(to: CGPoint(x: 13, y: 3.5))
            path.addLine(to: CGPoint(x: 13, y: 9))
            path.addCurve(
                to: CGPoint(x: 28, y: 22), control1: CGPoint(x: 13, y: 16), control2: CGPoint(x: 28, y: 14))
            path.addLine(to: CGPoint(x: 28, y: 37))
            path.addQuadCurve(to: CGPoint(x: 25, y: 40), control: CGPoint(x: 28, y: 40))
            path.addLine(to: CGPoint(x: 3, y: 40))
            path.addQuadCurve(to: CGPoint(x: 0, y: 37), control: CGPoint(x: 0, y: 40))
            path.addLine(to: CGPoint(x: 0, y: 20))
            path.addCurve(
                to: CGPoint(x: 6, y: 9), control1: CGPoint(x: 0, y: 14), control2: CGPoint(x: 6, y: 14))
            path.closeSubpath()
        }
    }

    /// Around the handle too.
    private var jerrycanOutline: Path {
        Path { path in
            path.move(to: CGPoint(x: 6.5, y: 1))
            path.addLine(to: CGPoint(x: 13, y: 1))
            path.addLine(to: CGPoint(x: 13, y: 6))
            path.addLine(to: CGPoint(x: 20, y: 6))
            path.addQuadCurve(to: CGPoint(x: 26, y: 12), control: CGPoint(x: 26, y: 6))
            path.addLine(to: CGPoint(x: 26, y: 17))
            path.addQuadCurve(to: CGPoint(x: 27, y: 22), control: CGPoint(x: 27, y: 19))
            path.addLine(to: CGPoint(x: 27, y: 36))
            path.addQuadCurve(to: CGPoint(x: 24, y: 39), control: CGPoint(x: 27, y: 39))
            path.addLine(to: CGPoint(x: 4, y: 39))
            path.addQuadCurve(to: CGPoint(x: 1, y: 36), control: CGPoint(x: 1, y: 39))
            path.addLine(to: CGPoint(x: 1, y: 20))
            path.addCurve(
                to: CGPoint(x: 6.5, y: 9), control1: CGPoint(x: 1, y: 14), control2: CGPoint(x: 6.5, y: 14))
            path.closeSubpath()
        }
    }

    private func bucketHandle(left: CGFloat, right: CGFloat, y: CGFloat, control: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: left, y: y))
            path.addQuadCurve(to: CGPoint(x: right, y: y), control: CGPoint(x: (left + right) / 2, y: control))
        }
    }

    private func straw(from y: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 11.5, y: y))
            path.addLine(to: CGPoint(x: 11.5, y: 3.5))
            path.addLine(to: CGPoint(x: 16.5, y: 1.2))
        }
    }
}

#Preview {
    ForEach([false, true], id: \.self) { isMissing in
        HStack(alignment: .bottom) {
            ForEach(PackageArt.Drawing.allCases, id: \.self) { drawing in
                PackageDrawing(art: PackageArt(drawing, PackageArt.palette(for: drawing)[0]), isMissing: isMissing)
            }
        }
    }
}
