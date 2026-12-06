#!/usr/bin/env python3
"""Convert the game's shaders to Metal (build time; no Vulkan runs).

shaders.py SPIRV_DIR OUT_DIR [--spirv-cross PATH] [-j N]

SPIRV_DIR holds <hash>.spv files (the engine's stage blobs, captured by the renderer with RT_RN_SHADER_DUMP=1:
src/render/rn_shader.m). Each becomes MSL (SPIRV-Cross, Metal 3, tier-2 argument buffers, entry point s_<hash>)
and all of them one metallib, OUT_DIR/doom.metallib, plus OUT_DIR/manifest.txt, which the renderer reads to bind
the engine's resources:

  S <hash> <vert|frag|comp>                     a shader
  P <hash> <buffer index> <size>                 push constants (bytes) at this buffer index
  T <hash> <set> <buffer index> <size>           descriptor set -> argument buffer at this buffer index, size bytes
  F <hash> <set> <binding> <offset> <count> <kind>   an argument buffer entry: kind b (buffer; B: one the shader writes), t (texture),
                                                     s (sampler), w (writable texture)
  A <hash> <location>                            vertex input attribute
  C <hash> <color index>                         fragment output
  W <hash> <x> <y> <z>                           compute workgroup size

SPIRV-Cross keeps only the resources a stage uses and numbers their argument buffer ids itself, so entries are
mapped back to the engine's (set, binding) through the reflection's variable ids. Tier-2 argument buffers hold one
8-byte value per element (GPU address, texture or sampler resource ID), laid out in declaration order."""
import sys, os, re, json, subprocess, glob, tempfile, concurrent.futures as cf
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rt_shaders, rt_glue   # ray tracing stages: rewritten to compute modules, glued into rt.metal

args = [a for a in sys.argv[1:]]
# RT_SHADER_TARGET=ios builds the library for iPhoneOS (ios/README: the metallib goes next to the app's executable)
MTARGET = ['-mios-version-min=26.0'] if os.environ.get('RT_SHADER_TARGET') == 'ios' else ['-mmacosx-version-min=15.0']
def opt(name, default):
    if name in args:
        i = args.index(name); v = args[i + 1]; del args[i:i + 2]; return v
    return default
xc = opt('--spirv-cross', None)
if not xc:
    cands = sorted(glob.glob(os.path.expanduser('~/VulkanSDK/*/macOS/bin/spirv-cross')))
    xc = cands[-1] if cands else 'spirv-cross'
jobs = int(opt('-j', str(os.cpu_count() or 8)))
# --source: no offline Metal compiler (it comes with Xcode, not the Command Line Tools): the shaders are left as
# Metal source the app compiles with macOS's own compiler (OUT_DIR/source: batch_*.metal, rt.metal, manifest.txt)
source = '--source' in args
if source: args.remove('--source')
# --one <spv>: a single shader into OUT_DIR/<hash>.metal (in its namespace, as a --source batch holds it) and
# OUT_DIR/<hash>.manifest. The app runs this for a shader its library does not have (src/render/rn_pipeline.m).
one = opt('--one', None)
if one: src, out = None, args[0]
else: src, out = args[0], args[1]
rt_mods = {}
os.makedirs(os.path.join(out, 'msl'), exist_ok=True)
os.makedirs(os.path.join(out, 'air'), exist_ok=True)

STAGE = {'vert': 'vertex', 'frag': 'fragment', 'comp': 'kernel'}
RT_STAGES = {'rgen', 'rchit', 'rahit', 'rmiss'}

# experiment: vertex shaders whose output is not flipped
NO_FLIP = set(os.environ.get('NO_FLIP', '').split(','))
def convert(path):
    h = os.path.basename(path)[:-4]
    refl = json.loads(subprocess.run([xc, path, '--reflect'], capture_output=True, text=True, check=True).stdout)
    ep = refl['entryPoints'][0]
    stage = ep['mode']
    rt = stage in RT_STAGES
    if rt:   # ray tracing: the compute rewrite (tools/rt_shaders.py) goes through the rest as a compute shader
        data, rt_stage, _ = rt_shaders.rewrite(open(path, 'rb').read())
        path = os.path.join(tempfile.mkdtemp(), h + '.spv'); open(path, 'wb').write(data)
        refl = json.loads(subprocess.run([xc, path, '--reflect'], capture_output=True, text=True, check=True).stdout)
        ep = refl['entryPoints'][0]; stage = 'comp'
    if stage not in STAGE: return h, None, 'stage %s' % stage
    fn = 's_' + h
    cmd = [xc, path, '--msl', '--msl-version', '30000', '--msl-argument-buffers', '--msl-argument-buffer-tier', '2',
           '--rename-entry-point', ep['name'], fn, stage]
    if rt: cmd += ['--msl-discrete-descriptor-set', '7']
    if stage == 'vert' and h not in NO_FLIP: cmd.append('--flip-vert-y')   # Vulkan clip space y points down, Metal's up
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode: return h, None, r.stderr.strip()[:200]
    # Metal has no doubles: the few shaders that use them (number formatting) run in float
    msl = re.sub(r'\bdouble([234]?)\b', r'float\1', r.stdout)
    # A vertex at w = -inf is how a shader kills its triangles (watergbuffer: grid cells without water). Apple's
    # clipper doesn't drop those triangles; it clips them into slivers that reach the near plane (the cyan water haze
    # in the e1m1 intro). An all-NaN position makes the GPU cull every primitive that touches the vertex.
    if stage == 'vert':
        msl = re.sub(r'gl_Position = float4\([^;]*as_type<float>\(0xff800000u /\* -inf \*/\)\);',
                     'gl_Position = float4(as_type<float>(0x7fc00000u /* NaN: culls the primitive */));', msl)
    if not rt: open(os.path.join(out, 'msl', h + '.metal'), 'w').write(msl)
    # variable id -> (set, binding, kind) from the reflection
    var = {}
    for k, kind in (('ubos', 'b'), ('ssbos', 'b'), ('textures', 't'), ('separate_images', 't'),
                    ('separate_samplers', 's'), ('images', 'w'), ('acceleration_structures', 'b')):
        for v in refl.get(k, []):
            m = re.search(r'(\d+)$', v['name'])
            if m: var[m.group(1)] = (v['set'], v['binding'], kind)
    lines = ['S %s %s' % (h, stage)]
    # argument buffer structs: struct spvDescriptorSetBufferN { <type> m_<id> [[id(k)]]; ... }
    sets = {}
    for m in re.finditer(r'struct spvDescriptorSetBuffer(\d+)\n\{\n(.*?)\n\};', msl, re.S):
        s = int(m.group(1)); off = 0
        for fl in m.group(2).split('\n'):
            fm = re.search(r'\bm_(\d+)(Smplr)?(?:\s*\[(\d+)\])?\s*\[\[id\((\d+)\)\]\]', fl)
            if not fm:
                if '[[id(' in fl: print('  unparsed argument buffer field:', h, fl.strip(), file=sys.stderr)
                continue
            vid, cnt = fm.group(1), int(fm.group(3) or 1)
            am = re.match(r'\s*(?:const\s+)?array<.*,\s*(\d+)>\s+m_', fl)   # array<texture2d<float>, N> m_x
            if am: cnt = int(am.group(1))
            if vid in var:
                vs, vb, kind = var[vid]
                if fm.group(2): kind = 's'   # the sampler half of a combined image sampler
                elif kind == 't' and ('access::write' in fl or 'access::read_write' in fl): kind = 'w'
                elif kind == 'b' and re.match(r'\s*device\s', fl): kind = 'B'   # a storage buffer the shader writes
                lines.append('F %s %d %d %d %d %s' % (h, vs, vb, off, cnt, kind))
            off += 8 * cnt
        sets[s] = off
    # the entry point's buffers
    sig = re.search(r'(?:vertex|fragment|kernel) [^\n]*\b%s\((.*?)\)\n' % fn, msl, re.S)
    if sig:
        for pm in re.finditer(r'spvDescriptorSetBuffer(\d+)& \w+ \[\[buffer\((\d+)\)\]\]', sig.group(1)):
            s = int(pm.group(1)); lines.append('T %s %d %d %d' % (h, s, int(pm.group(2)), sets.get(s, 0)))
    for pc in refl.get('push_constants', []):
        tname = pc['type']
        size = 0
        t = refl.get('types', {}).get(tname)
        if t:
            for mem in t.get('members', []):
                size = max(size, mem.get('offset', 0) + 16)
        pm = re.search(r'constant \w+& %s \[\[buffer\((\d+)\)\]\]' % re.escape('_' + pc['name'].lstrip('_')), sig.group(1)) if sig else None
        if not pm and sig:
            pm = re.search(r'constant %s& \w+ \[\[buffer\((\d+)\)\]\]' % re.escape(tname), sig.group(1))
        if pm: lines.append('P %s %s %d' % (h, pm.group(1), size))
    for a in refl.get('inputs', []) if stage == 'vert' else []:
        if 'location' in a: lines.append('A %s %d' % (h, a['location']))
    for o in refl.get('outputs', []) if stage == 'frag' else []:
        if 'location' in o: lines.append('C %s %d' % (h, o['location']))
    if stage == 'comp' and not rt:
        ws = ep.get('workgroup_size', [1, 1, 1])
        lines.append('W %s %d %d %d' % (h, ws[0], ws[1], ws[2]))
    if rt:
        try: text, params = rt_glue.module_msl(h, msl, rt_stage)
        except Exception as e: return h, None, 'rt glue: %s' % e
        rt_mods[h] = (rt_stage, text, params, set(sets))
    return h, lines, None

def compile_air(h):
    m = os.path.join(out, 'msl', h + '.metal'); a = os.path.join(out, 'air', h + '.air')
    if os.path.exists(a) and os.path.getmtime(a) >= os.path.getmtime(m): return h, None
    r = subprocess.run(['xcrun', *(['-sdk', 'iphoneos'] if os.environ.get('RT_SHADER_TARGET') == 'ios' else []), 'metal', '-std=metal3.0', *MTARGET, '-O2', '-w', '-c', m, '-o', a], capture_output=True, text=True)
    return h, (r.stderr.strip()[:300] if r.returncode else None)

if one:
    h, lines, err = convert(one)
    if err or h in rt_mods: sys.exit('shader %s: %s' % (h, err or 'a ray tracing stage'))
    drop = re.compile(r'^\s*(#include <[a-z_/.]+>|using namespace metal;)\s*$')
    body = '\n'.join(l for l in open(os.path.join(out, 'msl', h + '.metal')).read().split('\n') if not drop.match(l))
    open(os.path.join(out, h + '.metal'), 'w').write(
        '#include <metal_stdlib>\n#include <metal_atomic>\n#include <simd/simd.h>\nusing namespace metal;\nnamespace n%s {\n%s\n}\n' % (h, body))
    open(os.path.join(out, h + '.manifest'), 'w').write('\n'.join(lines) + '\n')
    sys.exit(0)
spv = sorted(glob.glob(os.path.join(src, '*.spv')))
manifest, failed = [], []
with cf.ThreadPoolExecutor(jobs) as ex:
    for h, lines, err in ex.map(convert, spv):
        if err: failed.append((h, err))
        else: manifest += lines
ok = [l.split()[1] for l in manifest if l.startswith('S ') and l.split()[1] not in rt_mods]
# ray tracing: every module in one file (rt.metal -> air/rt.air), module indices in the manifest
rt_air = None
if rt_mods:
    order = sorted(rt_mods)
    mods = [(h,) + rt_mods[h] for h in order]
    manifest += ['R %s %d %s' % (h, k, rt_mods[h][0]) for k, h in enumerate(order)]
    open(os.path.join(out, 'rt.metal'), 'w').write(rt_glue.generate(mods))
    rt_air = os.path.join(out, 'air', 'rt.air')
    if source: rt_air = None; print('rt.metal: %d ray tracing modules (source)' % len(mods))
    else:
        r = subprocess.run(['xcrun', *(['-sdk', 'iphoneos'] if os.environ.get('RT_SHADER_TARGET') == 'ios' else []), 'metal', '-std=metal3.1', *MTARGET, '-O2', '-w', '-c', os.path.join(out, 'rt.metal'), '-o', rt_air],
                           capture_output=True, text=True)
        if r.returncode:
            print('rt.metal: ' + r.stderr.strip()[:3000]); rt_air = None
            manifest = [l for l in manifest if not l.startswith('R ')]
        else: print('rt.metal: %d ray tracing modules' % len(mods))
if source:
    # Each shader in a namespace of its own (every one defines the same helper types), a few dozen to a file: macOS
    # compiles source a library at a time, and a failure costs one batch, not all of them.
    HEADER = '#include <metal_stdlib>\n#include <metal_atomic>\n#include <simd/simd.h>\nusing namespace metal;\n'
    DROP = re.compile(r'^\s*(#include <[a-z_/.]+>|using namespace metal;)\s*$')
    bad = {h for h, _ in failed}
    sd = os.path.join(out, 'source'); os.makedirs(sd, exist_ok=True)
    for f in os.listdir(sd):
        if f.endswith('.metal'): os.remove(os.path.join(sd, f))
    names = [h for h in ok if h not in bad]; PER = 40
    for b in range(0, len(names), PER):
        parts = [HEADER]
        for h in names[b:b + PER]:
            body = '\n'.join(l for l in open(os.path.join(out, 'msl', h + '.metal')).read().split('\n') if not DROP.match(l))
            parts.append('namespace n%s {\n%s\n}\n' % (h, body))
        open(os.path.join(sd, 'batch_%03d.metal' % (b // PER)), 'w').write(''.join(parts))
    if rt_mods: open(os.path.join(sd, 'rt.metal'), 'w').write(open(os.path.join(out, 'rt.metal')).read())
    manifest = [l for l in manifest if l.split()[1] not in bad]
    open(os.path.join(sd, 'manifest.txt'), 'w').write('\n'.join(manifest) + '\n')
    print('%d shaders -> %s (Metal source, %d failed)' % (len(names) + len(rt_mods), sd, len(failed)))
    for h, e in failed[:20]: print('  %s: %s' % (h, e))
    sys.exit(0)
with cf.ThreadPoolExecutor(jobs) as ex:
    for h, err in ex.map(compile_air, ok):
        if err: failed.append((h, 'metal: ' + err))
bad = {h for h, _ in failed}
manifest = [l for l in manifest if l.split()[1] not in bad]
airs = [os.path.join(out, 'air', h + '.air') for h in ok if h not in bad] + ([rt_air] if rt_air else [])
lib = os.path.join(out, 'doom.metallib')
# metallib takes the list through a response file (thousands of shaders)
rsp = os.path.join(out, 'air.rsp'); open(rsp, 'w').write('\n'.join(airs))
subprocess.run(['xcrun', 'metallib', '@' + rsp, '-o', lib], check=True)
open(os.path.join(out, 'manifest.txt'), 'w').write('\n'.join(manifest) + '\n')
print('%d shaders -> %s (%d failed)' % (len(airs), lib, len(failed)))
for h, e in failed[:20]: print('  %s: %s' % (h, e))
