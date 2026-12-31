// v15 加载基准（Mac 上 swiftc -O 编译运行）：对比旧 JSON 三件套的
// JSONDecoder 解析+建表 与 tkdata.tkb 二进制解析+建表（与生产
// LightPinyinEngine.TkbLoader 同步骤：词池/词条/L2 字典/L1 varint
// 平坦数组）。用法：bench_load <Shared目录>
import Foundation

let dir = CommandLine.arguments[1]
func url(_ name: String) -> URL { URL(fileURLWithPath: dir).appendingPathComponent(name) }
func time<T>(_ label: String, _ body: () -> T) -> T {
    var best = Double.greatestFiniteMagnitude
    var result: T!
    for _ in 0..<3 {
        let t0 = Date()
        result = body()
        best = min(best, Date().timeIntervalSince(t0))
    }
    print("\(label): \(String(format: "%.3f", best))s")
    return result
}

struct JEntry: Decodable { let word: String; let pinyin: [String]; let freq: Int }
struct JPair: Decodable {
    let word: String; let lp: Int; let s: Int
    init(from d: Decoder) throws {
        var c = try d.unkeyedContainer()
        word = try c.decode(String.self); lp = try c.decode(Int.self); s = try c.decode(Int.self)
    }
}

let jsonCounts = time("JSON decode+build") { () -> (Int, Int, Int) in
    let dec = JSONDecoder()
    let entries = try! dec.decode([JEntry].self, from: Data(contentsOf: url("dict.json")))
    let big = try! dec.decode([String: [JPair]].self, from: Data(contentsOf: url("bigrams.json")))
    var table: [String: [String: (Int, Int)]] = [:]
    var pairs = 0
    for (a, ps) in big {
        var m: [String: (Int, Int)] = [:]
        for p in ps { m[p.word] = (p.lp, p.s); pairs += 1 }
        table[a] = m
    }
    let uni = try! dec.decode([String: Int].self, from: Data(contentsOf: url("unigrams.json")))
    return (entries.count, pairs, uni.count + table.count * 0)
}
print("  entries=\(jsonCounts.0) l2pairs=\(jsonCounts.1) unigrams=\(jsonCounts.2)")

let tkbCounts = time("TKB parse+build") { () -> (Int, Int, Int) in
    let b = [UInt8](try! Data(contentsOf: url("tkdata.tkb")))
    func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
    var secs: [(Int, Int)] = []
    for i in 0..<8 { secs.append((u32(8 + 8 * i), u32(12 + 8 * i))) }
    func pool(_ sec: Int) -> [String] {
        let base = secs[sec].0
        let n = u32(base)
        var offs: [Int] = []
        for i in 0...n { offs.append(u32(base + 4 + 4 * i)) }
        let blob = base + 4 + 4 * (n + 1)
        return (0..<n).map { String(decoding: b[(blob + offs[$0])..<(blob + offs[$0 + 1])], as: UTF8.self) }
    }
    let words = pool(0)
    let syllables = pool(1)
    var entries = 0
    do {
        let base = secs[2].0
        let n = u32(base)
        var pos = base + 4
        for _ in 0..<n {
            let nsyl = Int(b[pos + 8]); pos += 9 + 2 * nsyl; entries += 1
        }
        _ = syllables
    }
    var l2pairs = 0
    do {
        let base = secs[5].0
        let na = u32(base)
        let recBase = base + 4 + 12 * na
        var table: [String: [String: (Int, Int)]] = [:]
        for i in 0..<na {
            let io = base + 4 + 12 * i
            let aid = u32(io), roff = u32(io + 4), cnt = u32(io + 8)
            var m: [String: (Int, Int)] = [:]
            for k in 0..<cnt {
                let ro = recBase + 8 * (roff + k)
                m[words[u32(ro)]] = (u16(ro + 4), u16(ro + 6)); l2pairs += 1
            }
            table[words[aid]] = m
        }
    }
    var l1pairs = 0
    do {
        let base = secs[6].0
        let na = u32(base)
        let blobBase = base + 4 + 12 * na
        var total = 0
        for i in 0..<na { total += u32(base + 4 + 12 * i + 8) }
        var keys: [UInt64] = []
        var counts: [UInt32] = []
        keys.reserveCapacity(total); counts.reserveCapacity(total)
        for i in 0..<na {
            let io = base + 4 + 12 * i
            let aid = u32(io), roff = u32(io + 4), cnt = u32(io + 8)
            var pos = blobBase + roff
            var prev = 0
            for _ in 0..<cnt {
                var delta = 0, shift = 0
                while true { let by = b[pos]; pos += 1; delta |= Int(by & 0x7F) << shift; if by & 0x80 == 0 { break }; shift += 7 }
                var c = 0; shift = 0
                while true { let by = b[pos]; pos += 1; c |= Int(by & 0x7F) << shift; if by & 0x80 == 0 { break }; shift += 7 }
                prev += delta
                keys.append(UInt64(aid) << 32 | UInt64(prev)); counts.append(UInt32(c)); l1pairs += 1
            }
        }
    }
    return (entries, l2pairs, l1pairs)
}
print("  entries=\(tkbCounts.0) l2pairs=\(tkbCounts.1) l1pairs=\(tkbCounts.2)")
