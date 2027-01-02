# Procedural tack textures (no source images): tileable leather, wool cloth with a
# woven trim border, hammered iron, painted wood. numpy only; written as JPG/PNG with
# Blender's image API. Base colour sRGB; metallic-roughness (glTF: G = roughness,
# B = metallic) and normal maps are linear data (Non-Color).
import numpy as np
import os


def _noise(shape, lo, hi, rng):
    """tileable band-limited noise: white noise filtered to frequencies lo..hi (cycles per tile)"""
    h, w = shape
    n = rng.standard_normal(shape)
    F = np.fft.fft2(n)
    fy = np.fft.fftfreq(h)[:, None] * h
    fx = np.fft.fftfreq(w)[None, :] * w
    f = np.sqrt(fx * fx + fy * fy)
    m = np.exp(-((np.log(np.maximum(f, 1e-3)) - np.log(np.sqrt(lo * hi))) ** 2) / (2 * (np.log(hi / lo) / 2.5) ** 2))
    m[0, 0] = 0
    out = np.real(np.fft.ifft2(F * m))
    return out / (out.std() + 1e-9)


def _aniso(shape, fx_band, fy_band, rng):
    """tileable noise stretched along x (streaks): frequency bands per axis"""
    h, w = shape
    n = rng.standard_normal(shape)
    F = np.fft.fft2(n)
    fy = np.abs(np.fft.fftfreq(h)[:, None] * h)
    fx = np.abs(np.fft.fftfreq(w)[None, :] * w)
    m = (fx <= fx_band) * np.exp(-((fy - fy_band) ** 2) / (2 * (fy_band * 0.5) ** 2))
    m[0, 0] = 0
    out = np.real(np.fft.ifft2(F * m))
    return out / (out.std() + 1e-9)


def _normal(height, strength):
    """tangent-space normal map (OpenGL / glTF: +Y up) from a tileable height field"""
    dx = (np.roll(height, -1, 1) - np.roll(height, 1, 1)) * 0.5 * strength
    dy = (np.roll(height, -1, 0) - np.roll(height, 1, 0)) * 0.5 * strength
    n = np.stack([-dx, dy, np.ones_like(height)], -1)
    n /= np.linalg.norm(n, axis=-1, keepdims=True)
    return n * 0.5 + 0.5


def _srgb(lin):
    lin = np.clip(lin, 0, 1)
    return np.where(lin <= 0.0031308, lin * 12.92, 1.055 * np.power(lin, 1 / 2.4) - 0.055)


def leather(size=512, seed=11):
    rng = np.random.default_rng(seed)
    sh = (size, size)
    grain = -np.abs(_noise(sh, 90, 170, rng))           # pebbled grain: creases are the low ridges
    pores = _noise(sh, 160, 240, rng) * 0.2
    scuff = _aniso(sh, 3, 30, rng)                     # long scuffs / stretch marks
    mott = _noise(sh, 2, 8, rng)                       # large-scale colour mottling (wear, oil)
    h = grain + pores + 0.15 * scuff
    base = np.array([0.060, 0.028, 0.012])             # linear, dark oiled brown (sRGB ~ 0.27, 0.18, 0.11)
    col = base[None, None, :] * (1 + 0.12 * mott[..., None] + 0.06 * grain[..., None])
    col = col * (1 + 0.25 * np.clip(scuff, 0, None)[..., None] * 0.4)
    rough = np.clip(0.58 + 0.07 * mott - 0.06 * grain + 0.04 * scuff, 0.42, 0.78)
    return dict(base=_srgb(col), rough=rough, metal=np.zeros(sh), normal=_normal(h, 0.55))


def iron(size=512, seed=23):
    rng = np.random.default_rng(seed)
    sh = (size, size)
    dents = _noise(sh, 6, 18, rng)
    fine = _noise(sh, 60, 140, rng)
    streak = _aniso(sh, 2, 60, rng)
    h = 0.8 * dents + 0.15 * fine + 0.10 * streak
    base = np.array([0.53, 0.52, 0.50])               # linear, wrought iron reflectance
    patina = np.clip(-dents, 0, None)[..., None]       # darker oxide in the dents
    col = base[None, None, :] * (1 - 0.18 * patina) * (1 + 0.03 * fine[..., None])
    rough = np.clip(0.38 + 0.08 * np.abs(dents) + 0.05 * streak + 0.04 * fine, 0.25, 0.62)
    return dict(base=_srgb(col), rough=rough, metal=np.ones(sh), normal=_normal(h, 0.9))


def wood(size=512, seed=37):
    rng = np.random.default_rng(seed)
    sh = (size, size)
    rings = _aniso(sh, 4, 24, rng)
    fine = _aniso(sh, 12, 90, rng)
    knot = _noise(sh, 2, 5, rng)
    h = 0.5 * rings + 0.25 * fine
    base = np.array([0.105, 0.045, 0.020])             # linear, stained and waxed wood
    col = base[None, None, :] * (1 + 0.12 * rings[..., None] + 0.06 * fine[..., None] + 0.10 * knot[..., None])
    rough = np.clip(0.42 + 0.06 * fine - 0.04 * rings, 0.3, 0.6)
    return dict(base=_srgb(col), rough=rough, metal=np.zeros(sh), normal=_normal(h, 0.3))


def cloth(w=1024, h=512, seed=51, trim_v=0.036, trim_u=0.045):
    """saddle cloth atlas: u along the horse (0 = rear .. 1 = front), v across (0 and 1 =
    the hems on both sides, 0.5 = over the spine). Red wool twill, ochre woven trim along
    the hems and the ends, a dark border line inside the trim."""
    rng = np.random.default_rng(seed)
    sh = (h, w)
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    period = 6.0
    twill = np.sin(2 * np.pi * (xx + yy) / period)      # diagonal ribs
    weft = np.sin(2 * np.pi * yy / (period * 0.5)) * 0.35
    fuzz = _noise(sh, 80, 250, rng)
    slub = _aniso(sh, 6, 50, rng)                       # uneven yarn
    mott = _noise(sh, 2, 7, rng)
    u = xx / w
    v = yy / h
    dv = np.minimum(v, 1 - v)
    du = np.minimum(u, 1 - u)
    trim = ((dv < trim_v) | (du < trim_u)).astype(np.float32)
    line = (((dv >= trim_v) & (dv < trim_v + 0.008)) | ((du >= trim_u) & (du < trim_u + 0.008) & (dv >= trim_v))).astype(np.float32)
    red = np.array([0.150, 0.012, 0.012])               # linear, madder-red wool (sRGB ~ 0.42, 0.10, 0.10)
    ochre = np.array([0.24, 0.13, 0.03])                # linear, ochre trim (sRGB ~ 0.53, 0.40, 0.19)
    dark = np.array([0.025, 0.010, 0.008])
    col = red[None, None, :] * (1 + 0.12 * mott[..., None] + 0.08 * slub[..., None])
    tcol = ochre[None, None, :] * (1 + 0.10 * mott[..., None])
    # the trim has its own (straight) weave: a chequer of floats
    chk = (np.sin(2 * np.pi * xx / 4.0) * np.sin(2 * np.pi * yy / 4.0) > 0).astype(np.float32)
    tcol = tcol * (0.85 + 0.15 * chk[..., None])
    col = col * (1 - trim[..., None]) + tcol * trim[..., None]
    col = col * (1 - line[..., None]) + dark[None, None, :] * line[..., None]
    col *= (1 + 0.06 * twill[..., None])
    hgt = (0.6 * twill + 0.3 * weft + 0.25 * fuzz + 0.2 * slub) * (1 - trim) + (0.5 * chk + 0.2 * fuzz) * trim
    hgt += 0.8 * trim  # the trim is a raised band
    rough = np.clip(0.88 + 0.04 * fuzz - 0.14 * trim, 0.6, 0.97)
    return dict(base=_srgb(col), rough=rough, metal=np.zeros(sh), normal=_normal(hgt, 0.9))


def save(bpy, name, rgb, out_dir, fmt="JPEG", quality=90, non_color=False):
    """rgb: (h, w, 3) floats 0..1, row 0 = top. Saved and reloaded so the exporter embeds the file."""
    h, w = rgb.shape[:2]
    im = bpy.data.images.new(name, w, h, alpha=False, float_buffer=False)
    if non_color:
        im.colorspace_settings.name = "Non-Color"
    px = np.ones((h, w, 4), np.float32)
    px[..., :3] = rgb[::-1]  # Blender rows start at the bottom
    im.pixels.foreach_set(px.ravel())
    ext = "jpg" if fmt == "JPEG" else "png"
    path = os.path.join(out_dir, f"{name}.{ext}")
    im.filepath_raw = path
    im.file_format = fmt
    sc = bpy.context.scene
    sc.render.image_settings.quality = quality
    im.save()
    bpy.data.images.remove(im)
    im = bpy.data.images.load(path, check_existing=False)
    im.name = name
    if non_color:
        im.colorspace_settings.name = "Non-Color"
    return im


def make_maps(bpy, out_dir):
    """returns {material: {"base": img, "mr": img, "normal": img}}"""
    os.makedirs(out_dir, exist_ok=True)
    gens = {"Tack_Leather": leather(), "Tack_Metal": iron(), "Tack_Cloth": cloth(), "Tack_Wood": wood()}
    out = {}
    for mat, m in gens.items():
        mr = np.stack([np.zeros_like(m["rough"]), m["rough"], m["metal"]], -1)
        out[mat] = {
            "base": save(bpy, f"{mat}_baseColor", m["base"], out_dir, "JPEG", 90),
            "mr": save(bpy, f"{mat}_metallicRoughness", mr, out_dir, "JPEG", 92, True),
            "normal": save(bpy, f"{mat}_normal", m["normal"], out_dir, "JPEG", 92, True),
        }
    return out
