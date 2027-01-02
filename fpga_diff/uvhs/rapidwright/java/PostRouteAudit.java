import com.xilinx.rapidwright.design.*;
import com.xilinx.rapidwright.device.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;

/**
 * Compare a routed DCP with the RapidWright stitch manifest. Require exact BELs,
 * keep cells and unprobed PIPs inside their bounds, and compare unprobed PIP
 * counts and hashes (zero deltas by default). Report probe growth and box exits.
 */
public class PostRouteAudit {
    private static long hashPIPs(Collection<PIP> pips) {
        long xorH = 0L;
        long sumH = 0L;
        for (PIP p : pips) {
            long h = 0x9E3779B97F4A7C15L;
            h ^= (long) p.getTile().getUniqueAddress() * 0xBF58476D1CE4E5B9L;
            h ^= ((long) p.getStartWireIndex() << 20) ^ (p.getEndWireIndex() & 0xFFFFFL);
            h ^= (h >>> 30);
            h *= 0xBF58476D1CE4E5B9L;
            h ^= (h >>> 27);
            xorH ^= h;
            sumH += h;
        }
        return xorH ^ Long.rotateLeft(sumH, 17);
    }

    private record NetSignature(int size, long hash) {}

    private record InstBounds(String hierPath, String prefix, String target, int minRow, int maxRow,
                              int minCrX, int maxCrX, int minCrY, int maxCrY,
                              int manifestCellCount, int manifestNetCount,
                              Map<String, String> expectedCells, Map<String, NetSignature> expectedNets) {
        static InstBounds parse(String line) {
            String[] p = line.split("\t");
            if (p.length < 13) throw new IllegalArgumentException("Malformed # INST header in manifest: " + line);
            return new InstBounds(p[1], p[1] + "/", p[2],
                Integer.parseInt(p[4]), Integer.parseInt(p[5]),
                Integer.parseInt(p[6]), Integer.parseInt(p[7]),
                Integer.parseInt(p[8]), Integer.parseInt(p[9]),
                Integer.parseInt(p[11]), Integer.parseInt(p[12]), new HashMap<>(), new HashMap<>());
        }

        boolean exitsBox(List<PIP> pips) {
            for (PIP p : pips) {
                int row = p.getTile().getRow();
                if (row < minRow || row > maxRow) return true;
            }
            return false;
        }
    }

    private static InstBounds ownerOf(List<InstBounds> insts, String name) {
        for (InstBounds ib : insts) {
            if (name.startsWith(ib.prefix)) return ib;
        }
        return null;
    }

    private static void printUsage() {
        System.err.println(
            "Usage: PostRouteAudit --manifest <stitched_manifest.tsv> --routed-dcp <pnr_routed.dcp>\n"
            + "                      [--routed-edf <pnr_routed.edf>] [--probed-nets <probed_core_nets.txt>]\n"
            + "                      [--allow-unprobed-deltas <N>]"
        );
    }

    public static void main(String[] args) throws Exception {
        String manifestPath = null, routedDcp = null, routedEdf = null, probedNetsPath = null;
        int allowUnprobedDeltas = 0;

        for (int i = 0; i < args.length; i++) {
            switch (args[i]) {
                case "--manifest":   manifestPath = args[++i]; break;
                case "--routed-dcp": routedDcp = args[++i]; break;
                case "--routed-edf": routedEdf = args[++i]; break;
                case "--probed-nets": probedNetsPath = args[++i]; break;
                case "--allow-unprobed-deltas": allowUnprobedDeltas = Integer.parseInt(args[++i]); break;
                case "--help":
                case "-h":
                    printUsage();
                    return;
                default:
                    throw new IllegalArgumentException("Unknown arg: " + args[i]);
            }
        }
        if (manifestPath == null || routedDcp == null) {
            printUsage();
            throw new IllegalArgumentException("Missing required --manifest or --routed-dcp");
        }

        Set<String> probedNets = new HashSet<>();
        if (probedNetsPath != null) {
            Path pp = Path.of(probedNetsPath);
            if (!Files.isRegularFile(pp)) {
                throw new IllegalArgumentException("Probed nets file not found: " + probedNetsPath);
            }
            for (String line : Files.readAllLines(pp)) {
                String s = line.trim();
                if (!s.isEmpty() && !s.startsWith("#")) probedNets.add(s);
            }
        }

        List<InstBounds> insts = new ArrayList<>();
        try (BufferedReader br = Files.newBufferedReader(Path.of(manifestPath))) {
            String line;
            while ((line = br.readLine()) != null) {
                if (line.isEmpty()) continue;
                if (line.startsWith("# INST\t")) {
                    insts.add(InstBounds.parse(line));
                } else if (line.startsWith("C\t") || line.startsWith("N\t")) {
                    int sep = line.indexOf('\t', 2);
                    String name = line.substring(2, sep);
                    InstBounds ib = ownerOf(insts, name);
                    if (line.charAt(0) == 'C') {
                        if (ib != null) ib.expectedCells.put(name, line.substring(sep + 1));
                    } else {
                        int hashSep = line.indexOf('\t', sep + 1);
                        int size = Integer.parseInt(line.substring(sep + 1, hashSep));
                        long hash = Long.parseUnsignedLong(line.substring(hashSep + 1), 16);
                        if (ib != null) ib.expectedNets.put(name, new NetSignature(size, hash));
                    }
                }
            }
        }
        if (insts.isEmpty()) {
            throw new IllegalStateException("No # INST entries found in manifest: " + manifestPath);
        }
        for (InstBounds ib : insts) {
            if (ib.expectedCells.size() != ib.manifestCellCount
                || ib.expectedNets.size() != ib.manifestNetCount) {
                throw new IllegalStateException("Incomplete manifest for " + ib.hierPath
                    + ": cells=" + ib.expectedCells.size() + "/" + ib.manifestCellCount
                    + " nets=" + ib.expectedNets.size() + "/" + ib.manifestNetCount);
            }
        }

        Design end = (routedEdf != null)
            ? Design.readCheckpoint(routedDcp, routedEdf)
            : Design.readCheckpoint(routedDcp);

        boolean allOk = true;
        int totalUnprobedDeltas = 0;
        int totalProbedMatched = 0;

        for (InstBounds ib : insts) {
            int cellExpected = ib.expectedCells.size();
            int cellOk = 0, cellDeltas = 0;
            for (Map.Entry<String, String> e : ib.expectedCells.entrySet()) {
                Cell f = end.getCell(e.getKey());
                if (f != null && f.isPlaced() && (f.getSiteName() + "/" + f.getBELName()).equals(e.getValue())) {
                    cellOk++;
                } else if (++cellDeltas <= 10) {
                    System.out.println("BEL_DELTA " + ib.hierPath + " " + e.getKey());
                }
            }

            int endStrayCells = 0;
            for (Cell f : end.getCells()) {
                if (f.isPlaced() && f.getName().startsWith(ib.prefix)) {
                    ClockRegion cr = f.getSite().getClockRegion();
                    if (cr != null && (cr.getColumn() < ib.minCrX || cr.getColumn() > ib.maxCrX
                        || cr.getRow() < ib.minCrY || cr.getRow() > ib.maxCrY)) {
                        endStrayCells++;
                    }
                }
            }

            int unprobed = 0, unprobedOk = 0, unprobedStray = 0;
            int probedInCore = 0, probedMissing = 0, probedGrew = 0, probedExitedBox = 0;
            long unprobedSrcPips = 0, unprobedEndPips = 0;

            for (Map.Entry<String, NetSignature> e : ib.expectedNets.entrySet()) {
                String nname = e.getKey();
                int expSz = e.getValue().size();
                long expH = e.getValue().hash();
                Net y = end.getNet(nname);
                if (probedNets.contains(nname)) {
                    probedInCore++;
                    if (y != null) {
                        totalProbedMatched++;
                        List<PIP> yPips = y.getPIPs();
                        if (yPips.size() >= expSz) probedGrew++;
                        boolean exited = ib.exitsBox(yPips);
                        if (exited) probedExitedBox++;
                        System.out.printf("PROBED_NET inst=%s net=%s pips=%d->%d exitedBox=%s%n",
                            ib.hierPath, nname, expSz, yPips.size(), exited);
                    } else {
                        probedMissing++;
                        System.out.printf("PROBED_NET_MISSING inst=%s net=%s%n", ib.hierPath, nname);
                    }
                } else {
                    unprobed++;
                    unprobedSrcPips += expSz;
                    if (y != null) {
                        List<PIP> yPips = y.getPIPs();
                        unprobedEndPips += yPips.size();
                        if (ib.exitsBox(yPips)) unprobedStray++;
                        if (yPips.size() == expSz && hashPIPs(yPips) == expH) {
                            unprobedOk++;
                        } else if (unprobed - unprobedOk <= 15) {
                            System.out.println("UNPROBED_PIP_DELTA " + ib.hierPath + " " + nname + " " + expSz + " -> " + yPips.size());
                        }
                    } else if (unprobed - unprobedOk <= 15) {
                        System.out.println("UNPROBED_PIP_DELTA " + ib.hierPath + " " + nname + " " + expSz + " -> missing");
                    }
                }
            }

            int unprobedDeltas = unprobed - unprobedOk;
            totalUnprobedDeltas += unprobedDeltas;
            double pctRetained = unprobed > 0 ? (100.0 * unprobedOk / unprobed) : 0.0;
            System.out.printf("POSTROUTE_AUDIT_INST inst=%s target=%s BEL=%d/%d strayCells=%d unprobedNets=%d/%d(%.4f%%) unprobedDeltas=%d unprobedStray=%d probedCoreNets=%d(missing=%d,grewOrEq=%d,exitedBox=%d) unprobedPIPs=%d->%d%n",
                ib.hierPath, ib.target, cellOk, cellExpected, endStrayCells,
                unprobedOk, unprobed, pctRetained, unprobedDeltas, unprobedStray,
                probedInCore, probedMissing, probedGrew, probedExitedBox, unprobedSrcPips, unprobedEndPips);

            if (cellExpected == 0 || unprobed == 0 || cellOk != cellExpected
                || endStrayCells != 0 || unprobedStray != 0 || probedMissing != 0) {
                allOk = false;
            }
        }

        if (!allOk || totalUnprobedDeltas > allowUnprobedDeltas) {
            throw new IllegalStateException("Post-route audit FAILED: allOk=" + allOk
                + " unprobedDeltas=" + totalUnprobedDeltas + " allowed=" + allowUnprobedDeltas);
        }
        System.out.printf("POSTROUTE_AUDIT_PASS cores=%d probedMatched=%d unprobedDeltas=%d%n",
            insts.size(), totalProbedMatched, totalUnprobedDeltas);
    }
}
