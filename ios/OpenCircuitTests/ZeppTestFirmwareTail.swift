// DualCircuit: the fake strap's device-info firmware strings, built once. Xcode 26.2's
// type checker times out on the long `[...] + Array(...) + [0] + ...` chains the tests used inline.
let zeppTestFirmwareTail: [UInt8] = {
    var bytes: [UInt8] = Array("9.9.9.9".utf8)
    bytes.append(0)
    bytes.append(contentsOf: Array("1.2.3.4".utf8))
    bytes.append(0)
    return bytes
}()
