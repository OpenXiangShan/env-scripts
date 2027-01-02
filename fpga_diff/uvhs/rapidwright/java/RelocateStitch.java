import com.xilinx.rapidwright.design.*;
import com.xilinx.rapidwright.device.*;
import com.xilinx.rapidwright.edif.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.regex.Pattern;

/**
 * Device-generic physical stitching and cross-SLR relocation engine for
 * reusing a single pre-implemented OOC core DCP across multiple FPGA slots
 * or multiple SLRs on the same FPGA with zero OOC recompiles.
 *
 * Target specs for --inst <hierPath>[:<target>]:
 *   - omitted or SAME : in-place stitch (dRow = 0; supports single- and multi-SLR cores)
 *   - SLR<k>          : cross-SLR relocation using device-derived SLR row pitch
 *   - DROW=<int>      : explicit tile-row translation delta
 *
 * Emits an optional compact manifest (--manifest) with exact BEL locations and
 * 64-bit order-independent signal-net PIP hashes so PostRouteAudit can verify
 * post-route physical fidelity while loading only the routed checkpoint.
 */
public class RelocateStitch {
    private static final Pattern CR_NAME_PATTERN = Pattern.compile("^(S\\d+)?X(\\d+)Y(\\d+)$");
    private static long lastNs = System.nanoTime();

    private static void step(String msg) {
        long now = System.nanoTime();
        double usedMiB = (Runtime.getRuntime().totalMemory() - Runtime.getRuntime().freeMemory()) / 1048576.0;
        System.out.printf("STAGE %s elapsed=%.3fs used=%.1fMiB%n", msg, (now - lastNs) * 1e-9, usedMiB);
        lastNs = now;
    }

    private static void check(boolean ok, String reason) {
        if (!ok) throw new IllegalStateException("CHECK_FAILED: " + reason);
    }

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

    private record SlrGeometry(int id, String name, int minRow, int maxRow, int minCol, int minCrY, int maxCrY) {}

    private static boolean emptyClockRegion(ClockRegion cr) {
        return cr == null || cr.getSLR() == null || cr.getUpperLeft() == null || cr.getLowerRight() == null;
    }

    private static Map<Integer, SlrGeometry> inspectDeviceSlrs(Device dev) {
        Map<Integer, int[]> agg = new TreeMap<>();
        for (ClockRegion[] row : dev.getClockRegions()) {
            for (ClockRegion cr : row) {
                if (emptyClockRegion(cr)) continue;
                int id = cr.getSLR().getId();
                int[] b = agg.computeIfAbsent(id, k -> new int[]{
                    Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE,
                    Integer.MAX_VALUE, Integer.MIN_VALUE
                });
                b[0] = Math.min(b[0], cr.getUpperLeft().getRow());
                b[1] = Math.max(b[1], cr.getLowerRight().getRow());
                b[2] = Math.min(b[2], cr.getUpperLeft().getColumn());
                b[3] = Math.min(b[3], cr.getRow());
                b[4] = Math.max(b[4], cr.getRow());
            }
        }
        Map<Integer, SlrGeometry> out = new TreeMap<>();
        for (SLR slr : dev.getSLRs()) {
            int[] b = agg.get(slr.getId());
            if (b != null) {
                out.put(slr.getId(), new SlrGeometry(slr.getId(), slr.getName(), b[0], b[1], b[2], b[3], b[4]));
            }
        }
        return out;
    }

    private static String formatPblock(int minCrX, int minCrY, int maxCrX, int maxCrY) {
        return String.format("CLOCKREGION_X%dY%d:CLOCKREGION_X%dY%d", minCrX, minCrY, maxCrX, maxCrY);
    }

    private static String formatPblock(Collection<ClockRegion> regions) {
        // Versal names use SLR-local axes, which can run opposite to the global grid.
        Map<String, int[]> bounds = new TreeMap<>();
        for (ClockRegion cr : regions) {
            var m = CR_NAME_PATTERN.matcher(cr.getName());
            check(m.matches(), "Unexpected Versal clock region: " + cr.getName());
            String slr = Objects.requireNonNullElse(m.group(1), "");
            int x = Integer.parseInt(m.group(2));
            int y = Integer.parseInt(m.group(3));
            int[] b = bounds.computeIfAbsent(slr, k -> new int[]{x, y, x, y});
            b[0] = Math.min(b[0], x);
            b[1] = Math.min(b[1], y);
            b[2] = Math.max(b[2], x);
            b[3] = Math.max(b[3], y);
        }
        check(!bounds.isEmpty(), "No clock regions in target pblock");
        StringJoiner ranges = new StringJoiner(",");
        bounds.forEach((slr, b) -> ranges.add(String.format("CLOCKREGION_%sX%dY%d:CLOCKREGION_%sX%dY%d",
            slr, b[0], b[1], slr, b[2], b[3])));
        return ranges.toString();
    }

    private static final class CoreBounds {
        int minRow = Integer.MAX_VALUE;
        int maxRow = Integer.MIN_VALUE;
        int minCrX = Integer.MAX_VALUE;
        int maxCrX = Integer.MIN_VALUE;
        int minCrY = Integer.MAX_VALUE;
        int maxCrY = Integer.MIN_VALUE;
        final Set<ClockRegion> clockRegions = new HashSet<>();
        final Set<Integer> slrIds = new TreeSet<>();
    }

    @SuppressWarnings("deprecation")
    private static Map<String, String> parentNetNames(Design design) {
        return design.getNetlist().getParentNetMapNames();
    }

    private static Set<String> collectBoundaryAndBufgNets(Design core, Map<String, String> parent) {
        Set<String> skip = new HashSet<>();
        for (EDIFNet logical : core.getTopEDIFCell().getNets()) {
            var ports = logical.getAllTopLevelPortInsts();
            if (ports == null || ports.isEmpty()) continue;
            skip.add(logical.getName());
            String pn = parent.get(logical.getName());
            if (pn != null) skip.add(pn);
        }
        for (Cell c : core.getCells()) {
            if (c.getType() != null && c.getType().startsWith("BUFG")) {
                SitePinInst sp = c.getSitePinFromLogicalPin("O", null);
                if (sp != null && sp.getNet() != null) {
                    skip.add(sp.getNet().getName());
                }
            }
        }
        skip.remove(null);
        return skip;
    }

    private static boolean isExcludedCoreNet(Net net, Set<String> edge, Map<String, String> parent) {
        return net.isClockNet() || edge.contains(net.getName()) || edge.contains(parent.get(net.getName()));
    }

    private static CoreBounds measureCoreBounds(Design core, Map<String, String> parent, Set<String> edge) {
        CoreBounds cb = new CoreBounds();
        for (SiteInst si : core.getSiteInsts()) {
            check(si.isPlaced(), "Unplaced SiteInst in core: " + si.getName());
            Tile t = si.getTile();
            cb.minRow = Math.min(cb.minRow, t.getRow());
            cb.maxRow = Math.max(cb.maxRow, t.getRow());
            ClockRegion cr = si.getSite().getClockRegion();
            if (cr != null && cb.clockRegions.add(cr)) {
                cb.minCrX = Math.min(cb.minCrX, cr.getColumn());
                cb.maxCrX = Math.max(cb.maxCrX, cr.getColumn());
                cb.minCrY = Math.min(cb.minCrY, cr.getRow());
                cb.maxCrY = Math.max(cb.maxCrY, cr.getRow());
                if (cr.getSLR() != null) cb.slrIds.add(cr.getSLR().getId());
            }
        }
        for (Net net : core.getNets()) {
            if (!net.isStaticNet() && isExcludedCoreNet(net, edge, parent)) {
                continue;
            }
            for (PIP p : net.getPIPs()) {
                int r = p.getTile().getRow();
                cb.minRow = Math.min(cb.minRow, r);
                cb.maxRow = Math.max(cb.maxRow, r);
            }
        }
        check(cb.minRow <= cb.maxRow && cb.minCrX <= cb.maxCrX, "Core DCP has no placed sites");
        return cb;
    }

    private static final class InstanceSpec {
        final String hierPath;
        final String targetSpec;
        final String prefix;
        int deltaRow;
        int dstMinRow, dstMaxRow;
        int dstMinCrX, dstMaxCrX;
        int dstMinCrY, dstMaxCrY;
        String pblockRange;

        Map<String, String> hookup;
        Map<String, String> expectedLocs;
        Map<String, Integer> expectedPipCounts;
        Map<String, Long> expectedPipHashes;
        int cellCount, siteCount;
        int internalNetCount;
        long internalPipCount;
        int gndPipCount, vccPipCount;
        int belAttrCount;
        int usedSitePipCount;

        // Observed after populateBlackBox, checked against the relocated core above.
        int placed, belMatches, strayCells, lockedNets, routeMatches;
        long lockedPips;

        InstanceSpec(String hierPath, String targetSpec) {
            this.hierPath = hierPath;
            this.targetSpec = targetSpec;
            this.prefix = hierPath + "/";
        }
    }

    private static InstanceSpec ownerOf(List<InstanceSpec> specs, String name) {
        for (InstanceSpec spec : specs) {
            if (name.startsWith(spec.prefix)) return spec;
        }
        return null;
    }

    private static void resolveTargetGeometry(Device dev, InstanceSpec spec, CoreBounds src, Map<Integer, SlrGeometry> slrs) {
        String raw = spec.targetSpec.toUpperCase(Locale.ROOT);
        if (raw.equals("SAME")) {
            spec.deltaRow = 0;
            spec.dstMinRow = src.minRow;
            spec.dstMaxRow = src.maxRow;
            spec.dstMinCrX = src.minCrX;
            spec.dstMaxCrX = src.maxCrX;
            spec.dstMinCrY = src.minCrY;
            spec.dstMaxCrY = src.maxCrY;
        } else if (raw.startsWith("SLR")) {
            int targetId = Integer.parseInt(raw.substring(3));
            check(src.slrIds.size() == 1,
                "Cross-SLR target " + raw + " requires a single-SLR OOC core; core spans SLRs " + src.slrIds);
            int srcId = src.slrIds.iterator().next();
            SlrGeometry srcSlr = slrs.get(srcId);
            SlrGeometry dstSlr = slrs.get(targetId);
            check(srcSlr != null && dstSlr != null,
                "Unknown SLR id for device: src=" + srcId + " dst=" + targetId + " available=" + slrs.keySet());
            if (targetId != srcId && (dev.getArchitecture() == FamilyType.VERSAL || dstSlr.minCol() != srcSlr.minCol())) {
                throw new IllegalStateException("Cross-SLR pure translation is unsupported on mirrored/2D SLR layouts "
                    + "such as VP1902; use cross-FPGA SAME or intra-SLR DROW=<±120*k>");
            }
            spec.deltaRow = dstSlr.minRow - srcSlr.minRow;
            int dCrY = dstSlr.minCrY - srcSlr.minCrY;
            spec.dstMinRow = src.minRow + spec.deltaRow;
            spec.dstMaxRow = src.maxRow + spec.deltaRow;
            spec.dstMinCrX = src.minCrX;
            spec.dstMaxCrX = src.maxCrX;
            spec.dstMinCrY = src.minCrY + dCrY;
            spec.dstMaxCrY = src.maxCrY + dCrY;
        } else if (raw.startsWith("DROW=")) {
            spec.deltaRow = Integer.parseInt(raw.substring(5));
            spec.dstMinRow = src.minRow + spec.deltaRow;
            spec.dstMaxRow = src.maxRow + spec.deltaRow;
            spec.dstMinCrX = Integer.MAX_VALUE;
            spec.dstMaxCrX = Integer.MIN_VALUE;
            spec.dstMinCrY = Integer.MAX_VALUE;
            spec.dstMaxCrY = Integer.MIN_VALUE;
        } else {
            throw new IllegalArgumentException("Unsupported target spec (expected SAME, SLRn, or DROW=<int>): " + spec.targetSpec);
        }
    }

    private static Map<String, String> portSignature(EDIFCell cell) {
        Map<String, String> m = new TreeMap<>();
        for (EDIFPort p : cell.getPorts()) {
            m.put(p.getName(), p.getDirection() + ":" + p.getWidth());
        }
        check(!m.isEmpty(), "Empty port signature on cell " + cell.getName());
        return m;
    }

    private static Map<String, String> portHookups(EDIFCellInst inst) {
        Map<String, String> hookups = new TreeMap<>();
        for (EDIFPortInst pi : inst.getPortInsts()) {
            hookups.put(pi.getName(), pi.getNet() == null ? "<UNCONNECTED>" : pi.getNet().getName());
        }
        return hookups;
    }

    private static Tile translateTile(Device dev, Tile src, int dRow) {
        if (dRow == 0) return src;
        int nr = src.getRow() + dRow;
        check(nr >= 0 && nr < dev.getRows(), "Tile row out of bounds: " + src + " + " + dRow);
        Tile dst = dev.getTile(nr, src.getColumn());
        check(dst != null && dst.getTileTypeEnum() == src.getTileTypeEnum(),
            "Tile type mismatch: " + src + "(" + src.getTileTypeEnum() + ") -> " + dst);
        return dst;
    }

    private static Site translateSite(Device dev, Site src, int dRow) {
        if (dRow == 0) return src;
        Tile dstTile = translateTile(dev, src.getTile(), dRow);
        int idx = src.getSiteIndexInTile();
        Site[] dstSites = dstTile.getSites();
        check(idx >= 0 && idx < dstSites.length, "Site index out of range in " + dstTile);
        Site dst = dstSites[idx];
        check(dst.getSiteTypeEnum() == src.getSiteTypeEnum(),
            "Site type mismatch: " + src + "(" + src.getSiteTypeEnum() + ") -> " + dst + "(" + dst.getSiteTypeEnum() + ")");
        return dst;
    }

    private static PIP translatePIP(Device dev, PIP src, int dRow) {
        if (dRow == 0) return src;
        Tile dstTile = translateTile(dev, src.getTile(), dRow);
        PIP probe = dstTile.getPIP(src.getStartWireIndex(), src.getEndWireIndex());
        check(probe != null, "Invalid translated PIP: " + src + " -> tile " + dstTile);
        PIP dst = new PIP(src, dstTile);
        check(dst.getStartWireIndex() == src.getStartWireIndex() && dst.getEndWireIndex() == src.getEndWireIndex(),
            "PIP wire index mismatch after copy");
        return dst;
    }

    private static List<PIP> relocatePIPs(Device dev, Net net, InstanceSpec spec) {
        List<PIP> src = net.getPIPs();
        List<PIP> dst = spec.deltaRow == 0 ? src : new ArrayList<>(src.size());
        for (PIP p : src) {
            PIP translated = translatePIP(dev, p, spec.deltaRow);
            int row = translated.getTile().getRow();
            check(row >= spec.dstMinRow && row <= spec.dstMaxRow,
                "PIP row out of target band: " + translated + " row=" + row + " net=" + net.getName());
            if (spec.deltaRow != 0) dst.add(translated);
        }
        if (spec.deltaRow != 0) net.setPIPs(dst);
        return dst;
    }

    private static String candidateLine(String target, int dRow, String pblock, Collection<String> crs,
                                        int badSites, long badPips) {
        return String.format("CANDIDATE target=%s drow=%d pblock=%s crs=%s bad_sites=%d bad_pips=%d",
            target, dRow, pblock, String.join(",", crs), badSites, badPips);
    }

    private static void checkRelocFeasibility(String coreDcp, String coreEdf, List<String> report) {
        Design core = (coreEdf != null) ? Design.readCheckpoint(coreDcp, coreEdf) : Design.readCheckpoint(coreDcp);
        Device dev = core.getDevice();
        Map<Integer, SlrGeometry> slrs = inspectDeviceSlrs(dev);
        Map<String, String> parent = parentNetNames(core);
        Set<String> edge = collectBoundaryAndBufgNets(core, parent);
        CoreBounds cb = measureCoreBounds(core, parent, edge);
        boolean isVersal = dev.getArchitecture() == FamilyType.VERSAL;
        String crRange = isVersal ? formatPblock(cb.clockRegions)
            : String.format("X%dY%d:X%dY%d", cb.minCrX, cb.minCrY, cb.maxCrX, cb.maxCrY);
        System.out.printf("CORE_BOUNDS device=%s slrs=%s rows=%d..%d cr=%s sites=%d cells=%d%n",
            dev.getName(), cb.slrIds, cb.minRow, cb.maxRow, crRange,
            core.getSiteInsts().size(), core.getCells().size());
        if (report != null) {
            String srcPb = isVersal ? crRange : formatPblock(cb.minCrX, cb.minCrY, cb.maxCrX, cb.maxCrY);
            String crs = String.join(",", cb.clockRegions.stream().map(ClockRegion::getName).sorted().toList());
            String ids = String.join(",", cb.slrIds.stream().map(String::valueOf).toList());
            report.add(String.format("CORE_BOUNDS device=%s slrs=%s rows=%d..%d pblock=%s crs=%s sites=%d cells=%d",
                dev.getName(), ids, cb.minRow, cb.maxRow, srcPb, crs, core.getSiteInsts().size(), core.getCells().size()));
            if (cb.slrIds.size() != 1) {
                Set<String> sameCrs = new TreeSet<>(cb.clockRegions.stream().map(ClockRegion::getName).toList());
                ClockRegion[][] fullGrid = dev.getClockRegions();
                if (isVersal) {
                    Map<Integer, int[]> perSlr = new HashMap<>();
                    for (ClockRegion cr : cb.clockRegions) {
                        if (emptyClockRegion(cr)) continue;
                        int[] b = perSlr.computeIfAbsent(cr.getSLR().getId(),
                            k -> new int[]{cr.getRow(), cr.getRow(), cr.getColumn(), cr.getColumn()});
                        b[0] = Math.min(b[0], cr.getRow());
                        b[1] = Math.max(b[1], cr.getRow());
                        b[2] = Math.min(b[2], cr.getColumn());
                        b[3] = Math.max(b[3], cr.getColumn());
                    }
                    for (int[] b : perSlr.values()) {
                        for (ClockRegion cr : collectBand(fullGrid, b[0], b[1], b[2], b[3])) sameCrs.add(cr.getName());
                    }
                } else {
                    for (ClockRegion cr : collectBand(fullGrid, cb.minCrY, cb.maxCrY, cb.minCrX, cb.maxCrX)) {
                        sameCrs.add(cr.getName());
                    }
                }
                report.add(candidateLine("SAME", 0, srcPb, sameCrs, 0, 0));
            }
        }
        if (cb.slrIds.size() != 1) {
            System.out.println("RELOC_CHECK multi-SLR core: only SAME (dRow=0) cross-FPGA reuse applies");
            return;
        }
        int srcId = cb.slrIds.iterator().next();
        SlrGeometry srcSlr = slrs.get(srcId);
        record Candidate(String label, int dRow, String pblock, Set<String> bandCrs) {}
        List<Candidate> candidates = new ArrayList<>();
        ClockRegion[][] grid = dev.getClockRegions();
        if (isVersal) {
            ClockRegion src = grid[cb.minCrY][cb.minCrX];
            int height = cb.maxCrY - cb.minCrY + 1;
            for (int y = srcSlr.minCrY; y + height - 1 <= srcSlr.maxCrY; y++) {
                int lastY = y + height - 1;
                ClockRegion dst = grid[y][cb.minCrX];
                if (emptyClockRegion(src) || emptyClockRegion(dst) || emptyClockRegion(grid[y][cb.maxCrX])
                    || emptyClockRegion(grid[lastY][cb.minCrX]) || emptyClockRegion(grid[lastY][cb.maxCrX])) continue;
                int dr = dst.getUpperLeft().getRow() - src.getUpperLeft().getRow();
                List<ClockRegion> band = collectBand(grid, y, lastY, cb.minCrX, cb.maxCrX);
                Set<String> bandCrs = new TreeSet<>(band.stream().map(ClockRegion::getName).toList());
                candidates.add(new Candidate("intra-SLR", dr, formatPblock(band), bandCrs));
            }
        } else {
            for (SlrGeometry dstSlr : slrs.values()) {
                int dCrY = dstSlr.minCrY - srcSlr.minCrY;
                List<ClockRegion> band = collectBand(grid, cb.minCrY + dCrY, cb.maxCrY + dCrY, cb.minCrX, cb.maxCrX);
                Set<String> bandCrs = new TreeSet<>(band.stream().map(ClockRegion::getName).toList());
                candidates.add(new Candidate(dstSlr.name, dstSlr.minRow - srcSlr.minRow,
                    formatPblock(cb.minCrX, cb.minCrY + dCrY, cb.maxCrX, cb.maxCrY + dCrY), bandCrs));
            }
        }
        for (Candidate candidate : candidates) {
            int dr = candidate.dRow();
            Set<String> dstCrs = new TreeSet<>(candidate.bandCrs());
            int siteOk = 0, siteBad = 0;
            for (SiteInst si : core.getSiteInsts()) {
                Site srcSite = si.getSite();
                Tile srcT = srcSite.getTile();
                int nr = srcT.getRow() + dr;
                Tile dstT = (nr >= 0 && nr < dev.getRows()) ? dev.getTile(nr, srcT.getColumn()) : null;
                int idx = srcSite.getSiteIndexInTile();
                if (dstT != null && dstT.getTileTypeEnum() == srcT.getTileTypeEnum()
                    && idx < dstT.getSites().length
                    && dstT.getSites()[idx].getSiteTypeEnum() == srcSite.getSiteTypeEnum()) {
                    siteOk++;
                    if (report != null && dstT.getSites()[idx].getClockRegion() != null) {
                        dstCrs.add(dstT.getSites()[idx].getClockRegion().getName());
                    }
                } else {
                    siteBad++;
                }
            }
            long pipOk = 0, pipBad = 0;
            for (Net n : core.getNets()) {
                if (!n.isStaticNet() && isExcludedCoreNet(n, edge, parent)) {
                    continue;
                }
                for (PIP p : n.getPIPs()) {
                    Tile srcT = p.getTile();
                    int nr = srcT.getRow() + dr;
                    Tile dstT = (nr >= 0 && nr < dev.getRows()) ? dev.getTile(nr, srcT.getColumn()) : null;
                    if (dstT != null && dstT.getTileTypeEnum() == srcT.getTileTypeEnum()
                        && dstT.getPIP(p.getStartWireIndex(), p.getEndWireIndex()) != null) {
                        pipOk++;
                    } else {
                        pipBad++;
                    }
                }
            }
            System.out.printf("RELOC_CHECK %s(dRow=%+d,pblock=%s): sites=%d/%d(bad=%d) pips=%d/%d(bad=%d)%n",
                candidate.label(), dr, candidate.pblock(),
                siteOk, siteOk + siteBad, siteBad, pipOk, pipOk + pipBad, pipBad);
            if (report != null) {
                String target = dr == 0 ? "SAME" : isVersal ? "DROW=" + dr : candidate.label();
                report.add(candidateLine(target, dr, candidate.pblock(), dstCrs, siteBad, pipBad));
            }
        }
    }

    private static List<ClockRegion> collectBand(ClockRegion[][] grid, int r0, int r1, int c0, int c1) {
        List<ClockRegion> band = new ArrayList<>();
        for (int r = r0; r <= r1; r++) {
            for (int c = c0; c <= c1; c++) {
                if (!emptyClockRegion(grid[r][c])) band.add(grid[r][c]);
            }
        }
        return band;
    }

    private static void relocateCoreInPlace(
        Design core,
        InstanceSpec spec,
        Map<Integer, SlrGeometry> slrs,
        Set<Site> allOccupiedDstSites,
        Set<PIP> accumGnd,
        Set<PIP> accumVcc
    ) {
        Device dev = core.getDevice();
        Map<String, String> parent = parentNetNames(core);
        Set<String> edge = collectBoundaryAndBufgNets(core, parent);
        CoreBounds srcBounds = measureCoreBounds(core, parent, edge);
        resolveTargetGeometry(dev, spec, srcBounds, slrs);
        int dRow = spec.deltaRow;

        // 1. Strip OOC-only XDC and HD.* properties so relocated cores never inherit source-SLR anchors.
        for (ConstraintGroup g : ConstraintGroup.values()) {
            var lines = core.getXDCConstraints(g);
            if (lines != null && !lines.isEmpty()) {
                System.out.printf("STRIP_OOC_XDC inst=%s group=%s lines=%d%n", spec.hierPath, g, lines.size());
                core.setXDCConstraints(new ArrayList<>(), g);
            }
        }
        EDIFCell topCell = core.getTopEDIFCell();
        for (String propKey : new ArrayList<>(topCell.getPropertiesMap().keySet())) {
            if (propKey.startsWith("HD.")) topCell.removeProperty(propKey);
        }
        for (EDIFPort port : topCell.getPorts()) {
            for (String propKey : new ArrayList<>(port.getPropertiesMap().keySet())) {
                if (propKey.startsWith("HD.")) port.removeProperty(propKey);
            }
        }

        // 2. Relocate all SiteInsts and verify disjoint destination footprint across instances.
        // Sort by tile row along the shift direction so overlapping DROW translations vacate
        // destination sites before another SiteInst moves into them.
        List<SiteInst> siteInsts = new ArrayList<>(core.getSiteInsts());
        if (dRow > 0) {
            siteInsts.sort(Comparator.comparingInt((SiteInst si) -> si.getTile().getRow()).reversed());
        } else if (dRow < 0) {
            siteInsts.sort(Comparator.comparingInt(si -> si.getTile().getRow()));
        }
        int sitePipBefore = 0, sitePipAfter = 0;
        boolean inferCrBounds = (spec.dstMinCrX > spec.dstMaxCrX);
        boolean isVersal = dev.getArchitecture() == FamilyType.VERSAL;
        Set<ClockRegion> dstClockRegions = new HashSet<>();
        for (SiteInst si : siteInsts) {
            sitePipBefore += si.getUsedSitePIPs().size();
            Site dstSite = translateSite(dev, si.getSite(), dRow);
            check(allOccupiedDstSites.add(dstSite),
                "Physical site collision across instances at " + dstSite + " for " + spec.hierPath);
            if (dRow != 0) si.place(dstSite);
            if (!si.getName().equals(dstSite.getName())) si.setName(dstSite.getName());
            sitePipAfter += si.getUsedSitePIPs().size();

            int row = si.getTile().getRow();
            check(row >= spec.dstMinRow && row <= spec.dstMaxRow,
                "SiteInst row out of target band: " + si.getSiteName() + " row=" + row);
            ClockRegion cr = si.getSite().getClockRegion();
            if (cr != null) {
                if (isVersal) dstClockRegions.add(cr);
                if (inferCrBounds) {
                    spec.dstMinCrX = Math.min(spec.dstMinCrX, cr.getColumn());
                    spec.dstMaxCrX = Math.max(spec.dstMaxCrX, cr.getColumn());
                    spec.dstMinCrY = Math.min(spec.dstMinCrY, cr.getRow());
                    spec.dstMaxCrY = Math.max(spec.dstMaxCrY, cr.getRow());
                } else {
                    check(cr.getColumn() >= spec.dstMinCrX && cr.getColumn() <= spec.dstMaxCrX
                        && cr.getRow() >= spec.dstMinCrY && cr.getRow() <= spec.dstMaxCrY,
                        "SiteInst CR out of target box: " + si.getSiteName() + " cr=" + cr.getName());
                }
            }
        }
        spec.pblockRange = isVersal ? formatPblock(dstClockRegions)
            : formatPblock(spec.dstMinCrX, spec.dstMinCrY, spec.dstMaxCrX, spec.dstMaxCrY);
        check(sitePipBefore == sitePipAfter, "SitePIP count changed during relocation: " + sitePipBefore + " -> " + sitePipAfter);
        spec.siteCount = siteInsts.size();
        spec.usedSitePipCount = sitePipAfter;

        // 3. Drop BELAttrs on nets unrouted in step 5 before translating their sites.
        Map<Site, SiteConfig> belAttrs = core.getBELAttrs();
        if (belAttrs != null && !belAttrs.isEmpty()) {
            record SavedAttr(Net net, Site dstSite, SiteTypeEnum siteType, BEL dstBel, String name, String val) {}
            List<SavedAttr> relocated = new ArrayList<>();
            boolean dropped = false;
            for (SiteConfig sc : belAttrs.values()) {
                Site dstSite = null;
                for (Map.Entry<BEL, Map<String, BELAttr>> e : sc.getBELAttributes().entrySet()) {
                    BEL dstBel = null;
                    for (BELAttr attr : e.getValue().values()) {
                        Net net = attr.getNet();
                        if (net != null && !net.isStaticNet() && isExcludedCoreNet(net, edge, parent)) {
                            dropped = true;
                            continue;
                        }
                        if (dstSite == null) dstSite = translateSite(dev, sc.getSite(), dRow);
                        if (dstBel == null) {
                            dstBel = dstSite.getBEL(e.getKey().getName());
                            check(dstBel != null, "Missing translated BEL " + e.getKey().getName() + " at " + dstSite);
                        }
                        relocated.add(new SavedAttr(net, dstSite, sc.getSiteTypeEnum(), dstBel, attr.getName(), attr.getValue()));
                    }
                }
            }
            if (dRow != 0 || dropped) {
                belAttrs.clear();
                for (SavedAttr a : relocated) {
                    core.addBELAttr(a.net(), a.dstSite(), a.siteType(), a.dstBel(), a.name(), a.val());
                }
            }
            spec.belAttrCount = relocated.size();
        }

        // 4. Record expected relocated Cell locations.
        spec.expectedLocs = new HashMap<>(core.getCells().size() * 2);
        for (Cell c : core.getCells()) {
            if (c.isPlaced()) {
                spec.cellCount++;
                spec.expectedLocs.put(c.getName(), c.getSiteName() + "/" + c.getBELName());
            }
        }

        // 5. Unroute clock/boundary nets; translate & hash all internal signal and static PIPs.
        spec.expectedPipCounts = new HashMap<>(core.getNets().size());
        spec.expectedPipHashes = new HashMap<>(core.getNets().size());
        int skippedNets = 0;
        long removedPips = 0;
        for (Net net : core.getNets()) {
            if (!net.isStaticNet() && isExcludedCoreNet(net, edge, parent)) {
                removedPips += net.getPIPs().size();
                net.unroute();
                skippedNets++;
                continue;
            }
            if (!net.isStaticNet() && net.getPIPs().isEmpty()) continue;
            List<PIP> pips = relocatePIPs(dev, net, spec);
            if (net.isStaticNet()) {
                boolean gnd = net.getType() == NetType.GND;
                Set<PIP> accumulated = gnd ? accumGnd : accumVcc;
                for (PIP p : pips) {
                    check(accumulated.add(p), "Static PIP collision across instances: " + p + " on " + net.getName());
                }
                if (gnd) spec.gndPipCount = pips.size();
                else spec.vccPipCount = pips.size();
            } else {
                spec.internalNetCount++;
                spec.internalPipCount += pips.size();
                spec.expectedPipCounts.put(net.getName(), pips.size());
                spec.expectedPipHashes.put(net.getName(), hashPIPs(pips));
            }
        }

        System.out.printf("RELOCATED inst=%s target=%s dRow=%d pblock=%s sites=%d cells=%d sitePIPs=%d belAttrs=%d internalNets=%d sigPIPs=%d gndPIPs=%d vccPIPs=%d skipNets=%d removedPIPs=%d%n",
            spec.hierPath, spec.targetSpec, dRow, spec.pblockRange, spec.siteCount, spec.cellCount,
            spec.usedSitePipCount, spec.belAttrCount, spec.internalNetCount, spec.internalPipCount,
            spec.gndPipCount, spec.vccPipCount, skippedNets, removedPips);
        check(spec.cellCount > 0 && spec.internalNetCount > 0 && spec.internalPipCount > 0,
            "Core OOC placement/routing is empty for " + spec.hierPath);
    }

    private static void verifyAndFixStaticNet(String label, Net net, Set<PIP> expected) {
        if (expected.isEmpty()) return;
        check(net != null, "Shell " + label + " net missing");
        Set<PIP> after = new HashSet<>(net.getPIPs());
        int restored = 0;
        for (PIP p : expected) if (after.add(p)) { net.addPIP(p); restored++; }
        int fixed = 0;
        for (PIP p : net.getPIPs()) if (expected.contains(p)) { p.setIsPIPFixed(true); fixed++; }
        check(fixed == expected.size(), label + " static PIP lock mismatch: " + fixed + "/" + expected.size());
        System.out.printf("STATIC_AUDIT %s expected=%d fixed=%d restored=%d%n", label, expected.size(), fixed, restored);
    }

    private static void printUsage() {
        System.err.println(
            "Usage:\n"
            + "  RelocateStitch --check-reloc --core-dcp <dcp> [--core-edf <edf>] [--report <path>]\n"
            + "  RelocateStitch --shell-dcp <dcp> [--shell-edf <edf>] --core-dcp <dcp> [--core-edf <edf>]\n"
            + "                 --inst <hierPath>[:<SAME|SLRn|DROW=int>] [--inst ...]\n"
            + "                 [--init-patch <hierCellPath>=<INIT>] [--out-dcp <dcp> | --dry-run]\n"
            + "                 [--manifest <tsv>] [--report <tsv>]"
        );
    }

    public static void main(String[] args) throws Exception {
        String shellDcp = null, shellEdf = null, coreDcp = null, coreEdf = null;
        String outDcp = null, manifestPath = null, reportPath = null;
        boolean dryRun = false, checkReloc = false;
        List<InstanceSpec> specs = new ArrayList<>();
        Map<String, String> initPatches = new LinkedHashMap<>();

        for (int i = 0; i < args.length; i++) {
            switch (args[i]) {
                case "--shell-dcp": shellDcp = args[++i]; break;
                case "--shell-edf": shellEdf = args[++i]; break;
                case "--core-dcp":  coreDcp  = args[++i]; break;
                case "--core-edf":  coreEdf  = args[++i]; break;
                case "--out-dcp":   outDcp   = args[++i]; break;
                case "--manifest":  manifestPath = args[++i]; break;
                case "--report":    reportPath = args[++i]; break;
                case "--dry-run":   dryRun   = true; break;
                case "--check-reloc": checkReloc = true; break;
                case "--inst": {
                    String raw = args[++i];
                    int sep = raw.lastIndexOf(':');
                    if (sep > 0 && sep < raw.length() - 1) {
                        specs.add(new InstanceSpec(raw.substring(0, sep), raw.substring(sep + 1)));
                    } else {
                        specs.add(new InstanceSpec(raw, "SAME"));
                    }
                    break;
                }
                case "--init-patch": {
                    String raw = args[++i];
                    int eq = raw.indexOf('=');
                    check(eq > 0 && eq < raw.length() - 1, "Bad --init-patch (expected cellPath=INIT): " + raw);
                    initPatches.put(raw.substring(0, eq), raw.substring(eq + 1));
                    break;
                }
                case "--help":
                case "-h":
                    printUsage();
                    return;
                default:
                    throw new IllegalArgumentException("Unknown arg: " + args[i]);
            }
        }

        if (checkReloc) {
            check(coreDcp != null, "--check-reloc requires --core-dcp");
            List<String> report = reportPath == null ? null : new ArrayList<>();
            checkRelocFeasibility(coreDcp, coreEdf, report);
            if (report != null) {
                Path dst = Paths.get(reportPath).toAbsolutePath();
                Files.createDirectories(dst.getParent());
                Path tmp = Files.createTempFile(dst.getParent(), dst.getFileName().toString(), ".tmp");
                try {
                    Files.write(tmp, report);
                    Files.move(tmp, dst, StandardCopyOption.REPLACE_EXISTING);
                } finally {
                    Files.deleteIfExists(tmp);
                }
            }
            return;
        }
        if (shellDcp == null || coreDcp == null || specs.isEmpty() || (!dryRun && outDcp == null)) {
            printUsage();
            throw new IllegalArgumentException("Missing required arguments");
        }

        Set<String> usedPaths = new HashSet<>();
        for (InstanceSpec s : specs) {
            check(usedPaths.add(s.hierPath), "Duplicate target instance: " + s.hierPath);
        }

        Design shell = (shellEdf != null)
            ? Design.readCheckpoint(shellDcp, shellEdf)
            : Design.readCheckpoint(shellDcp);
        step("read_shell");

        Map<Integer, SlrGeometry> slrs = inspectDeviceSlrs(shell.getDevice());
        Set<String> preShellRoutedNets = new HashSet<>();
        for (Net n : shell.getNets()) {
            if (!n.isStaticNet() && !n.getPIPs().isEmpty()) preShellRoutedNets.add(n.getName());
        }

        // Validate every blackbox socket in shell and snapshot port hookups.
        Map<String, String> expectedPortSig = null;
        for (InstanceSpec spec : specs) {
            EDIFHierCellInst hci = shell.getNetlist().getHierCellInstFromName(spec.hierPath);
            check(hci != null, "Blackbox instance not found in shell: " + spec.hierPath);
            EDIFCellInst inst = hci.getInst();
            if (!inst.isBlackBox()) {
                DesignTools.makeBlackBox(shell, spec.hierPath);
                hci = shell.getNetlist().getHierCellInstFromName(spec.hierPath);
                inst = hci.getInst();
            }
            check(inst.isBlackBox(), "Failed to ensure blackbox: " + spec.hierPath);
            Map<String, String> sig = portSignature(inst.getCellType());
            if (expectedPortSig == null) expectedPortSig = sig;
            else check(expectedPortSig.equals(sig), "Inconsistent socket ports at " + spec.hierPath);

            spec.hookup = portHookups(inst);
            System.out.printf("SOCKET_OK inst=%s target=%s ports=%d%n", spec.hierPath, spec.targetSpec, spec.hookup.size());
        }
        step("check_sockets");

        // Load and relocate one fresh OOC core Design per instance (0 OOC recompiles).
        Map<String, Design> blackBoxMap = new LinkedHashMap<>();
        Set<Site> allOccupiedDstSites = new HashSet<>();
        Set<PIP> expectedCoreGnd = new HashSet<>();
        Set<PIP> expectedCoreVcc = new HashSet<>();
        for (InstanceSpec spec : specs) {
            Design core = (coreEdf != null)
                ? Design.readCheckpoint(coreDcp, coreEdf)
                : Design.readCheckpoint(coreDcp);
            check(core.getDevice().getName().equals(shell.getDevice().getName()),
                "Device mismatch: core=" + core.getDevice().getName() + " shell=" + shell.getDevice().getName());
            check(portSignature(core.getTopEDIFCell()).equals(expectedPortSig),
                "Core/socket port signature mismatch for " + spec.hierPath);
            relocateCoreInPlace(core, spec, slrs, allOccupiedDstSites, expectedCoreGnd, expectedCoreVcc);
            blackBoxMap.put(spec.hierPath, core);
            step("relocate_" + spec.targetSpec);
        }

        // Preserve shell routing: unrouting boundary/clock nets was done on core above, so
        // constant-tied shell pins (e.g. hartid) will not wipe shell static GND/VCC trees.
        DesignTools.populateBlackBox(shell, blackBoxMap, true);
        step("populateBlackBox_all");

        // Apply optional LUT INIT patches (e.g. per-slot hart-id constants, 0 BEL/PIP deltas).
        if (!initPatches.isEmpty()) {
            Map<EDIFCell, Integer> cellRefCount = new IdentityHashMap<>();
            for (EDIFLibrary lib : shell.getNetlist().getLibraries()) {
                for (EDIFCell cell : lib.getCells()) {
                    for (EDIFCellInst child : cell.getCellInsts()) {
                        cellRefCount.merge(child.getCellType(), 1, Integer::sum);
                    }
                }
            }
            for (Map.Entry<String, String> e : initPatches.entrySet()) {
                EDIFHierCellInst hi = shell.getNetlist().getHierCellInstFromName(e.getKey());
                check(hi != null, "Missing cell for --init-patch: " + e.getKey());
                for (EDIFHierCellInst anc = hi.getParent(); anc != null; anc = anc.getParent()) {
                    int refs = cellRefCount.getOrDefault(anc.getCellType(), 0);
                    check(refs <= 1, "Refusing --init-patch on " + e.getKey()
                        + ": ancestor EDIFCell " + anc.getCellType().getName()
                        + " is shared across " + refs + " instances");
                }
                String before = hi.getInst().getProperty("INIT") != null ? hi.getInst().getProperty("INIT").getValue() : "<unset>";
                hi.getInst().addProperty("INIT", e.getValue());
                System.out.printf("INIT_PATCH %s %s -> %s%n", e.getKey(), before, e.getValue());
            }
        }

        // Verify and lock static nets (GND & VCC).
        verifyAndFixStaticNet("GND", shell.getGndNet(), expectedCoreGnd);
        verifyAndFixStaticNet("VCC", shell.getVccNet(), expectedCoreVcc);

        // Verify port hookup, BEL locations, signal PIP hashes, lock everything, and emit optional manifest.
        for (InstanceSpec spec : specs) {
            EDIFHierCellInst hci = shell.getNetlist().getHierCellInstFromName(spec.hierPath);
            check(hci != null && !hci.getCellType().isLeafCellOrBlackBox(),
                "Instance still blackbox after populate: " + spec.hierPath);
            check(portHookups(hci.getInst()).equals(spec.hookup), "Port hookup changed for " + spec.hierPath);
        }

        Path manifestDest = manifestPath == null ? null : Path.of(manifestPath);
        Path manifestTmp = null;
        try {
            if (manifestDest != null) {
                if (manifestDest.getParent() != null) Files.createDirectories(manifestDest.getParent());
                manifestTmp = manifestDest.resolveSibling(manifestDest.getFileName() + ".tmp");
            }
            try (BufferedWriter manifest = manifestTmp == null ? null : Files.newBufferedWriter(manifestTmp)) {
                if (manifest != null) {
                    manifest.write("# FORMAT rapidwright-reuse-manifest-v1\n");
                    for (InstanceSpec s : specs) {
                        manifest.write(String.format("# INST\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%d\t%d%n",
                            s.hierPath, s.targetSpec, s.deltaRow, s.dstMinRow, s.dstMaxRow,
                            s.dstMinCrX, s.dstMaxCrX, s.dstMinCrY, s.dstMaxCrY, s.pblockRange,
                            s.cellCount, s.internalNetCount));
                    }
                }
                for (Cell c : shell.getCells()) {
                    if (!c.isPlaced()) continue;
                    String name = c.getName();
                    InstanceSpec spec = ownerOf(specs, name);
                    if (spec == null) continue;
                    spec.placed++;
                    String rel = name.substring(spec.prefix.length());
                    String actual = c.getSiteName() + "/" + c.getBELName();
                    if (actual.equals(spec.expectedLocs.get(rel))) spec.belMatches++;
                    ClockRegion cr = c.getSite().getClockRegion();
                    if (cr != null && (cr.getColumn() < spec.dstMinCrX || cr.getColumn() > spec.dstMaxCrX
                        || cr.getRow() < spec.dstMinCrY || cr.getRow() > spec.dstMaxCrY)) {
                        spec.strayCells++;
                    }
                    c.setBELFixed(true);
                    c.setSiteFixed(true);
                    if (manifest != null) manifest.write("C\t" + name + "\t" + actual + "\n");
                }

                for (Net net : shell.getNets()) {
                    if (net.isStaticNet() || net.getPIPs().isEmpty()) continue;
                    String name = net.getName();
                    InstanceSpec spec = ownerOf(specs, name);
                    if (spec == null) {
                        check(preShellRoutedNets.contains(name),
                            "Unexpected routed non-static net outside target cores: " + name);
                        continue;
                    }
                    check(!net.isClockNet(), "Unexpected routed clock net in core: " + name);
                    String rel = name.substring(spec.prefix.length());
                    List<PIP> pips = net.getPIPs();
                    for (PIP p : pips) {
                        int row = p.getTile().getRow();
                        check(row >= spec.dstMinRow && row <= spec.dstMaxRow, "Stray PIP row in " + name + ": " + p);
                    }
                    int size = pips.size();
                    long hash = hashPIPs(pips);
                    if (Objects.equals(spec.expectedPipCounts.get(rel), size)
                        && Objects.equals(spec.expectedPipHashes.get(rel), hash)) {
                        spec.routeMatches++;
                    }
                    net.lockRouting();
                    spec.lockedNets++;
                    spec.lockedPips += size;
                    if (manifest != null) {
                        manifest.write("N\t" + name + "\t" + size + "\t" + Long.toHexString(hash) + "\n");
                    }
                }
            }

            // Verify SiteInst map consistency across shell.
            for (SiteInst si : shell.getSiteInsts()) {
                check(shell.getSiteInst(si.getName()) == si, "SiteInst name lookup broken for " + si.getName());
                if (si.isPlaced()) {
                    check(shell.getSiteInstFromSite(si.getSite()) == si, "SiteInst site lookup broken for " + si.getSiteName());
                }
            }

            StringBuilder rpt = new StringBuilder();
            rpt.append("inst\ttarget\tdeltaRow\tpblock\tplacedCells\tbelMatch\tstrayCells\tinternalNets\tpipHashMatch\ttotalSignalPIPs\tgndPIPs\tvccPIPs\tportsOK\n");
            for (InstanceSpec spec : specs) {
                System.out.printf("AUDIT_INST inst=%s target=%s dRow=%d pblock=%s placed=%d/%d belMatch=%d/%d stray=%d lockedNets=%d/%d pipHashMatch=%d/%d sigPIPs=%d/%d gnd=%d vcc=%d%n",
                    spec.hierPath, spec.targetSpec, spec.deltaRow, spec.pblockRange,
                    spec.placed, spec.cellCount, spec.belMatches, spec.cellCount, spec.strayCells,
                    spec.lockedNets, spec.internalNetCount, spec.routeMatches, spec.internalNetCount, spec.lockedPips, spec.internalPipCount,
                    spec.gndPipCount, spec.vccPipCount);

                check(spec.placed == spec.cellCount && spec.belMatches == spec.cellCount && spec.strayCells == 0,
                    "BEL audit failed for " + spec.hierPath);
                check(spec.lockedNets == spec.internalNetCount && spec.routeMatches == spec.internalNetCount && spec.lockedPips == spec.internalPipCount,
                    "PIP audit failed for " + spec.hierPath);

                rpt.append(String.format("%s\t%s\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d/%d%n",
                    spec.hierPath, spec.targetSpec, spec.deltaRow, spec.pblockRange,
                    spec.placed, spec.belMatches, spec.strayCells, spec.lockedNets, spec.routeMatches,
                    spec.lockedPips, spec.gndPipCount, spec.vccPipCount, spec.hookup.size(), spec.hookup.size()));
            }

            if (manifestTmp != null) {
                Files.move(manifestTmp, manifestDest, StandardCopyOption.REPLACE_EXISTING);
                manifestTmp = null;
            }
            if (reportPath != null) {
                Path rp = Paths.get(reportPath);
                if (rp.getParent() != null) Files.createDirectories(rp.getParent());
                Files.writeString(rp, rpt.toString());
            }
        } finally {
            if (manifestTmp != null) Files.deleteIfExists(manifestTmp);
        }
        step("audit_lock");

        if (!dryRun) {
            Path op = Paths.get(outDcp);
            if (op.getParent() != null) Files.createDirectories(op.getParent());
            shell.writeCheckpoint(outDcp);
            step("write_stitched");
        } else {
            System.out.println("DRY_RUN_COMPLETE");
        }
        System.out.println("RELOCATE_STITCH_PASS instances=" + specs.size());
    }
}
