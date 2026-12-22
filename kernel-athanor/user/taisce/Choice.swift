// [BM] Which disk the data volume is on (taisced(4)). Pure, for its host test: the disks are given as closures.

public enum VolumeChoice {
    /// What a disk's `ctl` says of it.
    public struct Unit: Sendable {
        /// The disk may not be written, or doesn't say that it may.
        public var readOnly: Bool
        /// Its partitions' names, `data` not among them.
        public var partitions: [String]
        public init(readOnly: Bool, partitions: [String]) { self.readOnly = readOnly; self.partitions = partitions }
    }

    /// What a disk's or a partition's bytes are.
    public enum Contents: Sendable { case volume, blank, other }

    /// Of the disks `names` (`/dev/sdF0`), in their order, the file the volume is on or is to be made on: a partition that holds a volume, or an
    /// empty one named `taisce`; on a disk without partitions, the disk, if it holds one or is empty. A disk that is read-only, or whose `ctl`
    /// (`unit`) can't be read, is passed over (`passed`) before anything on it is looked at: mounting a volume writes to it.
    public static func choose(_ names: [String], unit: (String) -> Unit?, contents: (String) -> Contents, passed: (String, Unit?) -> Void) -> String? {
        for name in names {
            let u = unit(name)
            guard let u, !u.readOnly else { passed(name, u); continue }
            for p in u.partitions {
                let path = name + "/" + p
                switch contents(path) {
                case .volume: return path
                case .blank: if p.utf8.elementsEqual("taisce".utf8) { return path }
                case .other: break
                }
            }
            if !u.partitions.isEmpty { continue }
            let path = name + "/data"
            switch contents(path) {
            case .volume, .blank: return path
            case .other: break
            }
        }
        return nil
    }
}
