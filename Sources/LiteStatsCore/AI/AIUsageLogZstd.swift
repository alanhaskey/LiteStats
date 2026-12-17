// RFC 8878: independent, dictionary-free zstd frames. macOS Compression does not
// expose zstd. Never send session contents to a subprocess or a third-party dylib.
// The caller commits the decoded events only after the entire frame succeeds.
struct AIUsageLogZstd {
    enum Failure: Error { case invalid, unsupportedWindowOrDictionary }
    private static let blockLimit = 128 * 1024
    private var history = [UInt8]()
    private var offsets = [1, 4, 8]
    private var huffman: Huffman?
    private var tables = [FSE?](repeating: nil, count: 3)

    static func frame(read: (Int) throws -> [UInt8], emit: (ArraySlice<UInt8>) -> Void) throws {
        func number(_ n: Int) throws -> Int {
            let bytes = try read(n)
            guard bytes.count == n else { throw Failure.invalid }
            return bytes.reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        guard try number(4) == 0xfd2fb528 else { throw Failure.invalid }
        let flags = try number(1), single = flags & 32 != 0, checksum = flags & 4 != 0
        guard flags & 8 == 0 else { throw Failure.invalid }
        let descriptor = single ? 0 : try number(1)
        let base = 1024 << (descriptor >> 3)
        let id = try number([0, 1, 2, 4][flags & 3])
        let sizeBytes = [single ? 1 : 0, 2, 4, 8][flags >> 6]
        let size = try number(sizeBytes) + (sizeBytes == 2 ? 256 : 0)
        let window = single ? size : base + (base >> 3) * (descriptor & 7)
        guard id == 0, size >= 0, window <= 16 << 20 else { throw Failure.unsupportedWindowOrDictionary }
        var decoder = Self(), total = 0, hash = XXH64()
        while true {
            let header = try number(3), length = header >> 3
            guard length <= min(window, blockLimit) else { throw Failure.invalid }
            // Keep the reference window plus at most one batch of slack, rather
            // than shifting the full window after every block of a long rollout.
            if decoder.history.count > window + (1 << 20) {
                decoder.history.removeFirst(decoder.history.count - window)
            }
            let start = decoder.history.count
            switch (header >> 1) & 3 {
            case 0:
                let raw = try read(length)
                guard raw.count == length else { throw Failure.invalid }
                decoder.history += raw
            case 1:
                decoder.history += repeatElement(UInt8(try number(1)), count: length)
            case 2:
                let bytes = try read(length)
                guard bytes.count == length else { throw Failure.invalid }
                try decoder.block(bytes, window: window)
            default: throw Failure.invalid
            }
            let decoded = decoder.history[start...]
            guard decoded.count <= window else { throw Failure.invalid }
            total += decoded.count
            if checksum { hash.update(decoded) }
            emit(decoded)
            if header & 1 != 0 { break }
        }
        guard sizeBytes == 0 || total == size else { throw Failure.invalid }
        if checksum, try number(4) != hash.low32 { throw Failure.invalid }
    }

    // Forward little-endian fields and backwards entropy streams share bit order.
    private struct Bits {
        let bytes: [UInt8]
        var position = 0
        var remaining: Int { bytes.count * 8 - position }

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func take(_ n: Int) throws -> Bits {
            guard n >= 0, n <= remaining / 8 else { throw Failure.invalid }
            let start = position / 8
            position += n * 8
            return Bits(Array(bytes[start..<(start + n)]))
        }

        mutating func read(_ n: Int) throws -> Int {
            guard n <= remaining else { throw Failure.invalid }
            defer { position += n }
            return value(position, n)
        }

        mutating func reverseStream() throws -> Bits {
            var result = try take(remaining / 8)
            guard let marker = result.bytes.last, marker != 0 else { throw Failure.invalid }
            result.position = result.bytes.count * 8 - marker.leadingZeroBitCount - 1
            return result
        }

        mutating func pop(_ n: Int) throws -> Int {
            guard n <= position else { throw Failure.invalid }
            position -= n
            return value(position, n)
        }

        func value(_ start: Int, _ n: Int) -> Int {
            var v = 0
            for i in (start / 8)..<((start + n + 7) / 8) {
                v |= Int(bytes[i]) << ((i - start / 8) * 8)
            }
            return (v >> (start & 7)) & ((1 << n) - 1)
        }
    }

    // Finite State Entropy, RFC 8878 §4.1. Each slot describes one symbol
    // and a disjoint interval of states to use on the next transition.
    private struct FSE {
        struct Slot {
            let symbol: Int, bits: Int, base: Int
            func next(_ stream: inout Bits) throws -> Int { try base + stream.pop(bits) }
        }
        let log: Int, slots: [Slot]

        init(_ counts: [Int], log: Int) {
            self.log = log
            let size = 1 << log, step = (size >> 1) + (size >> 3) + 3
            var symbols = [Int](repeating: 0, count: size), upper = size, index = 0
            for (symbol, count) in counts.enumerated() where count == -1 {
                upper -= 1
                symbols[upper] = symbol
            }
            for (symbol, count) in counts.enumerated() where count > 0 {
                for _ in 0..<count {
                    symbols[index] = symbol
                    repeat { index = (index + step) & (size - 1) } while index >= upper
                }
            }
            var next = counts.map(abs)
            slots = symbols.map { symbol in
                let state = next[symbol]
                next[symbol] += 1
                let bits = log - (Int.bitWidth - state.leadingZeroBitCount - 1)
                return Slot(symbol: symbol, bits: bits, base: (state << bits) - size)
            }
        }

        init(constant: Int) {
            log = 0
            slots = [Slot(symbol: constant, bits: 0, base: 0)]
        }

        init(_ src: inout Bits, maxLog: Int, maxSymbol: Int) throws {
            let log = try src.read(4) + 5
            guard log <= maxLog else { throw Failure.invalid }
            var left = 1 << log, counts = [Int]()
            while left > 0 {
                let n = Int.bitWidth - (left + 1).leadingZeroBitCount
                let threshold = (1 << n) - left - 2
                var value = try src.read(n - 1)
                if value >= threshold, try src.read(1) != 0 { value += (1 << (n - 1)) - threshold }
                counts.append(value - 1)
                left -= abs(value - 1)
                if value == 1 {
                    var zeros: Int
                    repeat {
                        zeros = try src.read(2)
                        counts += repeatElement(0, count: zeros)
                        guard counts.count <= maxSymbol + 1 else { throw Failure.invalid }
                    } while zeros == 3
                }
                guard left >= 0, counts.count <= maxSymbol + 1 else { throw Failure.invalid }
            }
            src.position = (src.position + 7) & ~7
            self.init(counts, log: log)
        }
    }

    private struct Huffman {
        let width: Int
        var table = [(UInt8, Int)]()

        init(_ src: inout Bits) throws {
            let header = try src.read(8)
            var weights = [Int]()
            if header >= 128 {
                for _ in 0..<((header - 126) / 2) {
                    let pair = try src.read(8)
                    weights += [pair >> 4, pair & 15]
                }
                if weights.count > header - 127 { weights.removeLast() }
            } else {
                var data = try src.take(header)
                let fse = try FSE(&data, maxLog: 6, maxSymbol: 11)
                var bits = try data.reverseStream()
                var a = try bits.pop(fse.log), b = try bits.pop(fse.log)
                while true {
                    let slot = fse.slots[a]
                    weights.append(slot.symbol)
                    guard weights.count < 255 else { throw Failure.invalid }
                    if slot.bits > bits.position {
                        weights.append(fse.slots[b].symbol)
                        break
                    }
                    a = try slot.next(&bits)
                    swap(&a, &b)
                }
            }
            let sum = weights.reduce(0) { $0 + ((1 << $1) >> 1) }
            width = Int.bitWidth - sum.leadingZeroBitCount
            let rest = (1 << width) - sum
            guard width > 0, width <= 11, rest.nonzeroBitCount == 1 else { throw Failure.invalid }
            weights.append(Int.bitWidth - rest.leadingZeroBitCount)
            for weight in 1...width {
                for (symbol, w) in weights.enumerated() where w == weight {
                    table += repeatElement((UInt8(symbol), width + 1 - w), count: 1 << (w - 1))
                }
            }
            guard table.count == 1 << width else { throw Failure.invalid }
        }

        func decode(_ src: inout Bits, count: Int, into out: inout [UInt8]) throws {
            var bits = try src.reverseStream()
            for _ in 0..<count {
                let n = min(width, bits.position)
                let index = bits.value(bits.position - n, n) << (width - n)
                let (symbol, length) = table[index]
                guard length <= bits.position else { throw Failure.invalid }
                bits.position -= length
                out.append(symbol)
            }
            guard bits.position == 0 else { throw Failure.invalid }
        }
    }

    private mutating func literals(_ src: inout Bits) throws -> [UInt8] {
        let kind = try src.read(2), format = try src.read(2)
        if kind < 2 {
            if format & 1 == 0 { src.position -= 1 }
            let count = try src.read([5, 12, 5, 20][format])
            guard count <= Self.blockLimit else { throw Failure.invalid }
            if kind == 0 { return try src.take(count).bytes }
            return try [UInt8](repeating: UInt8(src.read(8)), count: count)
        }
        let width = [10, 10, 14, 18][format], count = try src.read(width)
        guard count <= Self.blockLimit else { throw Failure.invalid }
        let compressed = try src.read(width)
        var data = try src.take(compressed)
        if kind == 2 { huffman = try Huffman(&data) }
        guard let huffman else { throw Failure.invalid }
        var out = [UInt8]()
        out.reserveCapacity(count)
        if format != 0 {
            let sizes = try [data.read(16), data.read(16), data.read(16)]
            let segment = (count + 3) / 4
            guard 3 * segment <= count else { throw Failure.invalid }
            for size in sizes {
                var stream = try data.take(size)
                try huffman.decode(&stream, count: segment, into: &out)
            }
        }
        try huffman.decode(&data, count: count - out.count, into: &out)
        return out
    }

    // Standard distributions in LL, OF, ML order; the stacks persist across blocks.
    private static let defaults = [
        FSE([4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1], log: 6),
        FSE([1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1], log: 5),
        FSE([1,4,3,2,2,2,2,2,2] + Array(repeating: 1, count: 37) + Array(repeating: -1, count: 7), log: 6)
    ]
    private static let literalBits = Array(repeating: 0, count: 16) + [1,1,1,1,2,2,3,3,4] + Array(6...16)
    private static let matchBits = Array(repeating: 0, count: 32) + [1,1,1,1,2,2,3,3,4,4,5] + Array(7...16)
    private static let literalBase = bases(0, literalBits)
    private static let matchBase = bases(3, matchBits)
    private static func bases(_ start: Int, _ widths: [Int]) -> [Int] {
        var next = start
        return widths.map { width in
            defer { next += 1 << width }
            return next
        }
    }

    private mutating func block(_ bytes: [UInt8], window: Int) throws {
        var src = Bits(bytes)
        let literals = try literals(&src), end = history.count + Self.blockLimit
        var count = try src.read(8), cursor = 0
        if count == 255 { count = try 0x7f00 + src.read(16) }
        else if count >= 128 { count = try (count - 128) * 256 + src.read(8) }
        if count == 0 {
            guard src.remaining == 0 else { throw Failure.invalid }
            history += literals
            return
        }
        let modes = try src.read(8)
        guard modes & 3 == 0 else { throw Failure.invalid }
        for i in 0..<3 {
            let limit = [35, 31, 52][i]
            switch (modes >> (6 - 2 * i)) & 3 {
            case 0: tables[i] = Self.defaults[i]
            case 1:
                let symbol = try src.read(8)
                guard symbol <= limit else { throw Failure.invalid }
                tables[i] = FSE(constant: symbol)
            case 2: tables[i] = try FSE(&src, maxLog: i == 1 ? 8 : 9, maxSymbol: limit)
            default: break // reuse prior table
            }
        }
        guard let ll = tables[0], let of = tables[1], let ml = tables[2] else { throw Failure.invalid }
        var bits = try src.reverseStream()
        var l = try bits.pop(ll.log), o = try bits.pop(of.log), m = try bits.pop(ml.log)
        for index in 0..<count {
            let lit = ll.slots[l], offset = of.slots[o], match = ml.slots[m]
            let value = try (1 << offset.symbol) + bits.pop(offset.symbol)
            let run = try Self.matchBase[match.symbol] + bits.pop(Self.matchBits[match.symbol])
            let n = try Self.literalBase[lit.symbol] + bits.pop(Self.literalBits[lit.symbol])
            if index + 1 < count {
                l = try lit.next(&bits)
                m = try match.next(&bits)
                o = try offset.next(&bits)
            }
            guard cursor + n <= literals.count, history.count + n + run <= end else { throw Failure.invalid }
            history += literals[cursor..<(cursor + n)]
            cursor += n
            let distance: Int
            if value > 3 {
                distance = value - 3
                offsets.removeLast()
            } else {
                let repeatIndex = value - 1 + (n == 0 ? 1 : 0)
                if repeatIndex == 3 {
                    distance = offsets[0] - 1
                    offsets.removeLast()
                } else {
                    distance = offsets.remove(at: repeatIndex)
                }
            }
            offsets.insert(distance, at: 0)
            guard distance > 0, distance <= min(window, history.count) else { throw Failure.invalid }
            for _ in 0..<run { history.append(history[history.count - distance]) }
        }
        guard bits.position == 0, history.count + literals.count - cursor <= end else { throw Failure.invalid }
        history += literals[cursor...]
    }
}

// zstd's optional content checksum is the low half of XXH64(seed: 0).
private struct XXH64 {
    private static let p1: UInt64 = 11400714785074694791, p2: UInt64 = 14029467366897019727
    private static let p3: UInt64 = 1609587929392839161, p4: UInt64 = 9650029242287828579
    private static let p5: UInt64 = 2870177450012600261
    private var lanes: [UInt64] = [p1 &+ p2, p2, 0, 0 &- p1]
    private var tail = [UInt8]()
    private var length: UInt64 = 0

    private func rotate(_ v: UInt64, _ n: Int) -> UInt64 { (v << n) | (v >> (64 - n)) }
    private func round(_ v: UInt64, _ word: UInt64) -> UInt64 {
        rotate(v &+ word &* Self.p2, 31) &* Self.p1
    }

    mutating func update(_ block: ArraySlice<UInt8>) {
        length += UInt64(block.count)
        tail += block
        let end = tail.count & ~31
        tail.withUnsafeBytes { bytes in
            for i in stride(from: 0, to: end, by: 32) {
                for j in 0..<4 {
                    let word = bytes.loadUnaligned(fromByteOffset: i + j * 8, as: UInt64.self)
                    lanes[j] = round(lanes[j], UInt64(littleEndian: word))
                }
            }
        }
        tail.removeFirst(end)
    }

    var low32: Int {
        var hash = Self.p5
        if length >= 32 {
            hash = rotate(lanes[0], 1) &+ rotate(lanes[1], 7) &+ rotate(lanes[2], 12) &+ rotate(lanes[3], 18)
            for lane in lanes { hash = (hash ^ round(0, lane)) &* Self.p1 &+ Self.p4 }
        }
        hash &+= length
        var bytes = tail[...]
        func number(_ n: Int) -> UInt64 {
            defer { bytes.removeFirst(n) }
            return bytes.prefix(n).reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        while bytes.count >= 8 { hash = rotate(hash ^ round(0, number(8)), 27) &* Self.p1 &+ Self.p4 }
        if bytes.count >= 4 { hash = rotate(hash ^ (number(4) &* Self.p1), 23) &* Self.p2 &+ Self.p3 }
        while !bytes.isEmpty { hash = rotate(hash ^ (number(1) &* Self.p5), 11) &* Self.p1 }
        hash = (hash ^ (hash >> 33)) &* Self.p2
        hash = (hash ^ (hash >> 29)) &* Self.p3
        return Int((hash ^ (hash >> 32)) & 0xffff_ffff)
    }
}
