import simd

/// Mélange de peintures par la théorie de Kubelka-Munk : chaque couleur devient une réflectance sur 38 longueurs d'onde,
/// les coefficients d'absorption et de diffusion (K/S) se mélangent, puis la réflectance obtenue redevient une couleur.
/// Bleu et jaune donnent du vert, et non du gris comme un mélange RGB.
///
/// Méthode et tables reprises de spectral.js (Ronald van Wijnen, licence MIT, voir NOTICE.md). Différences : poids
/// linéaires (le pinceau mélange par petites quantités successives, qui doivent s'additionner), luminance calculée sur le
/// RGB, réflectance bornée à 0,002 (un noir pur garde un effet fini), couleurs HDR ramenées dans [0, 1] puis remises à
/// l'échelle. Même calcul dans le Metal (`metalSource`).
public enum PigmentMix {
    /// Base des réflectances (38 longueurs d'onde de 380 à 750 nm) : blanc, cyan, magenta, jaune, rouge, vert, bleu.
    static let basis: [[Float]] = [
        [1.00116073, 0.970585001, 0.990673557, 0.0210523372, 0.0315605738, 0.00955607476, 0.979404753],
        [1.00116065, 0.970592498, 0.990671525, 0.0210564628, 0.0315520718, 0.00955815801, 0.979400707],
        [1.00116032, 0.970625349, 0.990662582, 0.0210746179, 0.0315148216, 0.00956732454, 0.979382903],
        [1.00115867, 0.970786806, 0.990618108, 0.0211649058, 0.0313318045, 0.00961291263, 0.979294365],
        [1.0011526, 0.971368673, 0.990451481, 0.0215027957, 0.0306729858, 0.00978370904, 0.978963015],
        [1.00113253, 0.973163231, 0.989871081, 0.0226738799, 0.0286480477, 0.0103786227, 0.977814467],
        [1.00108501, 0.976740223, 0.988286609, 0.025823565, 0.0246450407, 0.0120026452, 0.974724321],
        [1.00099688, 0.981587605, 0.984290693, 0.0334879386, 0.0192960754, 0.0160977721, 0.967198482],
        [1.00086525, 0.986280266, 0.973934906, 0.0519069664, 0.0142066612, 0.0267061902, 0.949079658],
        [1.00069629, 0.989949148, 0.941817838, 0.100749015, 0.0102942609, 0.059555544, 0.900850129],
        [1.00050496, 0.992492702, 0.817390326, 0.2391299, 0.00761914605, 0.186039827, 0.763150445],
        [1.00030808, 0.99414568, 0.432472805, 0.534804312, 0.00589804108, 0.57057982, 0.465922172],
        [1.00011967, 0.995183975, 0.138453978, 0.797807579, 0.00482332478, 0.861467768, 0.20126328],
        [0.999952766, 0.99575675, 0.0537347217, 0.911449894, 0.00422987484, 0.94587909, 0.0877524413],
        [0.999821837, 0.995912818, 0.0292174997, 0.953797963, 0.00405991713, 0.970465486, 0.0457176793],
        [0.99973861, 0.995606158, 0.0213136518, 0.971241615, 0.00435336956, 0.97841363, 0.0284706051],
        [0.999709552, 0.994597601, 0.020134953, 0.979303124, 0.0053434426, 0.979589031, 0.0205271768],
        [0.99973193, 0.992215715, 0.0241323096, 0.98338012, 0.0076917201, 0.975533537, 0.0165302792],
        [0.999799436, 0.986236453, 0.0372236145, 0.985461247, 0.0135969796, 0.962288755, 0.0145135107],
        [0.99990033, 0.967943337, 0.0760506553, 0.986435047, 0.0316975443, 0.923121575, 0.0136003509],
        [1.00002041, 0.891285004, 0.205375472, 0.986738251, 0.107861196, 0.793434019, 0.0133604259],
        [1.00014479, 0.536202478, 0.541268903, 0.986617882, 0.463812603, 0.459270136, 0.0135488943],
        [1.00025998, 0.154108119, 0.815841685, 0.986277777, 0.847055405, 0.185574104, 0.0139594356],
        [1.0003558, 0.0574575093, 0.912817704, 0.985860592, 0.943185409, 0.088177496, 0.0144434256],
        [1.00042754, 0.0315349873, 0.94633983, 0.985474928, 0.968862151, 0.0543630229, 0.0148854441],
        [1.00047623, 0.022263392, 0.959927696, 0.985176935, 0.978030667, 0.0406288447, 0.0152254297],
        [1.00050721, 0.0182022841, 0.966260595, 0.984971574, 0.982043644, 0.0342215204, 0.0154592848],
        [1.00052519, 0.016299056, 0.96932597, 0.984846303, 0.983923624, 0.0311185791, 0.0156018026],
        [1.0005351, 0.0153656239, 0.970854537, 0.984775352, 0.984845484, 0.0295708898, 0.0156824871],
        [1.00054022, 0.0149111569, 0.971605067, 0.984738067, 0.985294276, 0.0288108739, 0.0157248764],
        [1.00054273, 0.014695434, 0.97196277, 0.984719648, 0.985507295, 0.0284486271, 0.0157458109],
        [1.0005439, 0.0145964147, 0.972127272, 0.984711023, 0.985605072, 0.0282820302, 0.0157556123],
        [1.00054448, 0.0145470157, 0.972209418, 0.984706683, 0.98565385, 0.0281988376, 0.0157605444],
        [1.00054477, 0.0145228772, 0.972249578, 0.984704554, 0.985677685, 0.0281581655, 0.0157629638],
        [1.0005449, 0.0145120341, 0.972267622, 0.984703596, 0.985688392, 0.028139891, 0.0157640526],
        [1.00054496, 0.0145066941, 0.972276509, 0.984703124, 0.985693665, 0.0281308902, 0.0157645892],
        [1.00054499, 0.0145044507, 0.972280243, 0.984702926, 0.98569588, 0.0281271087, 0.0157648148],
        [1.000545, 0.0145038009, 0.972281325, 0.984702868, 0.985696521, 0.0281260134, 0.0157648801],
    ]

    /// Fonctions colorimétriques CIE 1931 (2°) pondérées par l'illuminant D65, aux mêmes longueurs d'onde.
    static let observer: [SIMD3<Float>] = [
        [0.000064691999, 0.00000184428944, 0.000305017148],
        [0.0002194099, 0.00000620532359, 0.00103680667],
        [0.00112057435, 0.0000310096047, 0.00531313633],
        [0.00376661341, 0.000104748385, 0.0179543926],
        [0.0118805536, 0.00035364053, 0.0570775815],
        [0.0232864424, 0.000951471406, 0.113651619],
        [0.0345594182, 0.00228226317, 0.173358726],
        [0.0372237901, 0.00420732904, 0.196206576],
        [0.0324183761, 0.00668879837, 0.186082371],
        [0.0212332056, 0.00988839602, 0.139950475],
        [0.0104909908, 0.0152494514, 0.0891745294],
        [0.00329583758, 0.0214183109, 0.0478962114],
        [0.000507035163, 0.0334229302, 0.0281456254],
        [0.000948674206, 0.0513100135, 0.0161376623],
        [0.0062737181, 0.0704020839, 0.00775910192],
        [0.0168646242, 0.0878387073, 0.00429614837],
        [0.028689649, 0.0942490536, 0.00200550921],
        [0.0426748125, 0.0979566703, 0.00086147111],
        [0.0562547481, 0.0941521857, 0.000369038718],
        [0.0694703973, 0.0867810237, 0.000191428729],
        [0.0830531517, 0.0788565339, 0.000149555586],
        [0.0861260963, 0.0635267026, 0.0000923109285],
        [0.0904661377, 0.0537414168, 0.0000681349182],
        [0.0850038651, 0.0426460644, 0.0000288263656],
        [0.0709066691, 0.0316173493, 0.0000157671821],
        [0.0506288916, 0.0208852059, 0.0000039406041],
        [0.0354739619, 0.0138601101, 0.00000158401259],
        [0.0214682103, 0.0081026402, 0.0],
        [0.0125164568, 0.00463010226, 0.0],
        [0.00680458164, 0.00249138001, 0.0],
        [0.00346456579, 0.00125930337, 0.0],
        [0.00149760975, 0.000541646522, 0.0],
        [0.000769700481, 0.000277952892, 0.0],
        [0.000407368058, 0.000147108067, 0.0],
        [0.000169010403, 0.0000610327473, 0.0],
        [0.000095224515, 0.000034387323, 0.0],
        [0.0000490309873, 0.000017705986, 0.0],
        [0.0000199961492, 0.00000722097491, 0.0],
    ]

    /// Réflectance minimale : un noir parfait absorberait tout, quelle que soit sa part.
    static let floorReflectance: Float = 0.002
    /// Poids minimal d'une couleur : même très sombre, elle compte dans le mélange.
    static let floorLuminance: Float = 0.03

    static let basis8: [SIMD8<Float>] = basis.map { row in
        SIMD8<Float>(row[0], row[1], row[2], row[3], row[4], row[5], row[6], 0)
    }

    /// Part de blanc, cyan, magenta, jaune, rouge, vert, bleu d'une couleur linéaire dans [0, 1].
    @inline(__always)
    static func weights(_ c: SIMD3<Float>) -> SIMD8<Float> {
        let w = min(c.x, min(c.y, c.z))
        let r = c.x - w, g = c.y - w, b = c.z - w
        let cyan = min(g, b), magenta = min(r, b), yellow = min(r, g)
        let red = min(max(0, r - b), max(0, r - g))
        let green = min(max(0, g - b), max(0, g - r))
        let blue = min(max(0, b - g), max(0, b - r))
        return SIMD8<Float>(w, cyan, magenta, yellow, red, green, blue, 0)
    }

    @inline(__always)
    static func luminance(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    /// Mélange de `a` et `b` (RGB linéaires, éventuellement HDR) ; `t` = part de `b`, dans [0, 1].
    public static func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        if t <= 0 { return a }
        if t >= 1 { return b }
        let sa = max(1, max(a.x, max(a.y, a.z))), sb = max(1, max(b.x, max(b.y, b.z)))
        let na = simd_clamp(a / sa, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        let nb = simd_clamp(b / sb, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        let wa = (1 - t) * max(floorLuminance, luminance(na))
        let wb = t * max(floorLuminance, luminance(nb))
        let total = wa + wb
        let ka = weights(na), kb = weights(nb)
        var xyz = SIMD3<Float>(repeating: 0)
        for i in 0..<38 {
            let ra = max(floorReflectance, (ka * basis8[i]).sum())
            let rb = max(floorReflectance, (kb * basis8[i]).sum())
            let ks = ((1 - ra) * (1 - ra) / (2 * ra) * wa + (1 - rb) * (1 - rb) / (2 * rb) * wb) / total
            let r = 1 + ks - (ks * ks + 2 * ks).squareRoot()
            xyz += r * observer[i]
        }
        let x = xyz.x, y = xyz.y, z = xyz.z
        let rgb = SIMD3<Float>(3.24096994 * x - 1.53738318 * y - 0.498610760 * z,
                               -0.969243636 * x + 1.87596750 * y + 0.0415550574 * z,
                               0.0556300797 * x - 0.203976959 * y + 1.05697151 * z)
        return simd_max(rgb, SIMD3<Float>(repeating: 0)) * ((1 - t) * sa + t * sb)
    }

    /// Fonctions Metal `pigmentMix(a, b, t)` et leurs tables, à inclure dans une source de kernel.
    public static var metalSource: String {
        func number(_ v: Float) -> String { "\(v)" }
        let rows = basis.map { $0.map(number).joined(separator: ", ") }.joined(separator: ",\n    ")
        let eye = observer.map { "float3(\(number($0.x)), \(number($0.y)), \(number($0.z)))" }.joined(separator: ",\n    ")
        return """
        constant float PIGMENT_BASIS[266] = {
            \(rows)
        };
        constant float3 PIGMENT_OBSERVER[38] = {
            \(eye)
        };

        // Voir `PigmentMix.mix`.
        static float3 pigmentMix(float3 a, float3 b, float t) {
            if (t <= 0.0) { return a; }
            if (t >= 1.0) { return b; }
            float sa = max(1.0, max(a.x, max(a.y, a.z)));
            float sb = max(1.0, max(b.x, max(b.y, b.z)));
            float3 na = clamp(a / sa, 0.0, 1.0);
            float3 nb = clamp(b / sb, 0.0, 1.0);
            float wa = (1.0 - t) * max(\(number(floorLuminance)), 0.2126 * na.x + 0.7152 * na.y + 0.0722 * na.z);
            float wb = t * max(\(number(floorLuminance)), 0.2126 * nb.x + 0.7152 * nb.y + 0.0722 * nb.z);
            float total = wa + wb;
            float ka[7];
            float kb[7];
            {
                float w = min(na.x, min(na.y, na.z));
                float r = na.x - w, g = na.y - w, bl = na.z - w;
                ka[0] = w; ka[1] = min(g, bl); ka[2] = min(r, bl); ka[3] = min(r, g);
                ka[4] = min(max(0.0, r - bl), max(0.0, r - g));
                ka[5] = min(max(0.0, g - bl), max(0.0, g - r));
                ka[6] = min(max(0.0, bl - g), max(0.0, bl - r));
            }
            {
                float w = min(nb.x, min(nb.y, nb.z));
                float r = nb.x - w, g = nb.y - w, bl = nb.z - w;
                kb[0] = w; kb[1] = min(g, bl); kb[2] = min(r, bl); kb[3] = min(r, g);
                kb[4] = min(max(0.0, r - bl), max(0.0, r - g));
                kb[5] = min(max(0.0, g - bl), max(0.0, g - r));
                kb[6] = min(max(0.0, bl - g), max(0.0, bl - r));
            }
            float3 xyz = float3(0.0);
            for (int i = 0; i < 38; i++) {
                float ra = 0.0, rb = 0.0;
                for (int k = 0; k < 7; k++) {
                    ra += ka[k] * PIGMENT_BASIS[i * 7 + k];
                    rb += kb[k] * PIGMENT_BASIS[i * 7 + k];
                }
                ra = max(\(number(floorReflectance)), ra);
                rb = max(\(number(floorReflectance)), rb);
                float ks = ((1.0 - ra) * (1.0 - ra) / (2.0 * ra) * wa + (1.0 - rb) * (1.0 - rb) / (2.0 * rb) * wb) / total;
                float r = 1.0 + ks - sqrt(ks * ks + 2.0 * ks);
                xyz += r * PIGMENT_OBSERVER[i];
            }
            float3 rgb = float3(3.24096994 * xyz.x - 1.53738318 * xyz.y - 0.498610760 * xyz.z,
                                -0.969243636 * xyz.x + 1.87596750 * xyz.y + 0.0415550574 * xyz.z,
                                0.0556300797 * xyz.x - 0.203976959 * xyz.y + 1.05697151 * xyz.z);
            return max(rgb, float3(0.0)) * ((1.0 - t) * sa + t * sb);
        }
        """
    }
}
