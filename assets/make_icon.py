"""Иконка DiskGuard: хромированная D в фиолетовом неоновом щите на тёмном шлифованном металле.
Корпус, фаска и винты — как у иконки ZERKALO (общая тема).

Запуск: python3 assets/make_icon.py  → assets/icon.png (1024), assets/icon.icns.
"""
import os
import random
import subprocess
import tempfile

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
S = 1024
FONT = "/System/Library/Fonts/Supplemental/Arial Black.ttf"


def vgrad(w, h, stops):
    """Вертикальный градиент по списку (позиция 0..1, (r, g, b))."""
    img = Image.new("RGB", (w, h))
    px = img.load()
    for y in range(h):
        t = y / (h - 1)
        for i in range(len(stops) - 1):
            p0, c0 = stops[i]
            p1, c1 = stops[i + 1]
            if p0 <= t <= p1:
                k = (t - p0) / (p1 - p0) if p1 > p0 else 0
                c = tuple(int(c0[j] + (c1[j] - c0[j]) * k) for j in range(3))
                break
        for x in range(w):
            px[x, y] = c
    return img


def rounded_mask(w, h, r):
    m = Image.new("L", (w, h), 0)
    ImageDraw.Draw(m).rounded_rectangle((0, 0, w - 1, h - 1), r, fill=255)
    return m


def letter_mask(size, text="Z", font_size=600, skew=0.18):
    """Маска буквы с наклоном, как у логотипа в окне."""
    font = ImageFont.truetype(FONT, font_size)
    m = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(m)
    box = d.textbbox((0, 0), text, font=font)
    w, h = box[2] - box[0], box[3] - box[1]
    d.text(((size - w) / 2 - box[0], (size - h) / 2 - box[1]), text, font=font, fill=255)
    # наклон вправо (курсив)
    return m.transform(m.size, Image.AFFINE, (1, skew, -skew * size / 2, 0, 1, 0), Image.BICUBIC)


def shield_points(box, top, bottom, half_w):
    """Контур щита: верх с лёгким прогибом, прямые бока, внизу дуги к острию."""
    cx = box / 2
    shoulder = top + (bottom - top) * 0.42       # до сюда бока прямые
    pts = []
    for i in range(0, 21):                       # верх: края чуть выше середины
        t = i / 20
        pts.append((cx - half_w + 2 * half_w * t, top + 22 * (1 - (2 * t - 1) ** 2)))
    pts.append((cx + half_w, shoulder))          # правый прямой бок
    for i in range(1, 31):                       # правая дуга к острию
        t = i / 30
        pts.append((cx + half_w * (1 - t ** 1.6) ** 0.9, shoulder + (bottom - shoulder) * t))
    for i in range(29, 0, -1):                   # левая дуга от острия
        t = i / 30
        pts.append((cx - half_w * (1 - t ** 1.6) ** 0.9, shoulder + (bottom - shoulder) * t))
    pts.append((cx - half_w, shoulder))          # левый прямой бок
    return pts


def main():
    random.seed(11)
    pad, box, radius = 100, 824, 185

    # --- корпус: тёмный металл со шлифовкой (как у ZERKALO) ---
    body = vgrad(box, box, [(0, (94, 84, 110)), (0.45, (44, 37, 54)), (1, (24, 19, 30))])
    brush = Image.new("L", (box, box), 0)
    bd = ImageDraw.Draw(brush)
    for y in range(box):
        bd.line((0, y, box, y), fill=random.randint(0, 22))
    brush = brush.filter(ImageFilter.GaussianBlur(0.6))
    body = ImageChops.add(body, Image.merge("RGB", (brush, brush, brush)))

    base = rounded_mask(box, box, radius)
    def shifted(dx, dy):
        return ImageChops.offset(base, dx, dy)
    hi = ImageChops.subtract(base, shifted(8, 8)).filter(ImageFilter.GaussianBlur(2))
    lo = ImageChops.subtract(base, shifted(-8, -8)).filter(ImageFilter.GaussianBlur(2))
    body.paste(Image.new("RGB", (box, box), (185, 172, 205)), (0, 0), hi.point(lambda v: int(v * 0.8)))
    body.paste(Image.new("RGB", (box, box), (6, 7, 8)), (0, 0), lo.point(lambda v: int(v * 0.9)))
    bev = ImageDraw.Draw(body)
    for cx, cy in ((120, 120), (box - 120, 120), (120, box - 120), (box - 120, box - 120)):
        bev.ellipse((cx - 22, cy - 22, cx + 22, cy + 22), fill=(33, 28, 40), outline=(132, 120, 150), width=3)
        bev.line((cx - 13, cy + 8, cx + 13, cy - 8), fill=(152, 140, 170), width=5)

    # --- щит: тёмная утопленная заливка + фиолетовый неон по контуру ---
    pts = shield_points(box, 150, 655, 245)
    inner = Image.new("L", (box, box), 0)
    ImageDraw.Draw(inner).polygon(pts, fill=255)
    body.paste(Image.new("RGB", (box, box), (13, 10, 17)), (0, 0), inner.point(lambda v: int(v * 0.85)))

    line = Image.new("L", (box, box), 0)
    ImageDraw.Draw(line).line(pts + [pts[0]], fill=255, width=16, joint="curve")
    glow = line.filter(ImageFilter.GaussianBlur(22))
    green = Image.new("RGB", (box, box), (199, 125, 255))
    body.paste(green, (0, 0), glow.point(lambda v: min(255, int(v * 1.6))))
    body.paste(Image.new("RGB", (box, box), (232, 200, 255)), (0, 0), line)

    # --- хромированная D в щите ---
    lm = letter_mask(box, text="D", font_size=560, skew=0.14)
    lm = lm.crop(lm.getbbox())
    lw, lh = lm.size
    scale = 310 / lh
    lm = lm.resize((int(lw * scale), int(lh * scale)), Image.LANCZOS)
    lw, lh = lm.size
    x0, y0 = (box - lw) // 2, 225

    chrome = vgrad(lw, lh, [(0, (255, 255, 255)), (0.38, (205, 191, 224)), (0.5, (70, 60, 88)),
                            (0.68, (185, 163, 214)), (1, (243, 234, 255))])
    shadow = Image.new("L", (box, box), 0)
    shadow.paste(lm, (x0 + 10, y0 + 12))
    shadow = shadow.filter(ImageFilter.GaussianBlur(6))
    body.paste(Image.new("RGB", (box, box), (0, 0, 0)), (0, 0), shadow.point(lambda v: int(v * 0.85)))
    body.paste(chrome, (x0, y0), lm)
    edge = lm.filter(ImageFilter.FIND_EDGES).point(lambda v: 255 if v > 40 else 0)
    body.paste(Image.new("RGB", (lw, lh), (24, 19, 30)), (x0, y0), edge.point(lambda v: int(v * 0.6)))

    # --- индикатор «под охраной» под щитом ---
    lx, ly, lr = box // 2, 728, 26
    led_glow = Image.new("L", (box, box), 0)
    ImageDraw.Draw(led_glow).ellipse((lx - lr, ly - lr, lx + lr, ly + lr), fill=255)
    body.paste(green, (0, 0), led_glow.filter(ImageFilter.GaussianBlur(20)).point(lambda v: int(v * 0.9)))
    led = ImageDraw.Draw(body)
    led.ellipse((lx - lr - 6, ly - lr - 6, lx + lr + 6, ly + lr + 6), fill=(21, 17, 26), outline=(122, 110, 140), width=3)
    led.ellipse((lx - lr, ly - lr, lx + lr, ly + lr), fill=(199, 125, 255))
    led.ellipse((lx - lr + 9, ly - lr + 7, lx - 2, ly - 4), fill=(240, 220, 255))

    # --- сборка с тенью ---
    out = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    sh = Image.new("L", (S, S), 0)
    ImageDraw.Draw(sh).rounded_rectangle((pad, pad + 14, pad + box, pad + box + 14), radius, fill=150)
    sh = sh.filter(ImageFilter.GaussianBlur(18))
    out.paste(Image.new("RGBA", (S, S), (0, 0, 0, 255)), (0, 0), sh)
    out.paste(body.convert("RGBA"), (pad, pad), rounded_mask(box, box, radius))
    ImageDraw.Draw(out).rounded_rectangle((pad, pad, pad + box - 1, pad + box - 1), radius, outline=(6, 7, 8, 255), width=3)

    png = os.path.join(HERE, "icon.png")
    out.save(png)
    with tempfile.TemporaryDirectory() as tmp:
        iset = os.path.join(tmp, "icon.iconset")
        os.mkdir(iset)
        for sz in (16, 32, 128, 256, 512):
            out.resize((sz, sz), Image.LANCZOS).save(os.path.join(iset, f"icon_{sz}x{sz}.png"))
            out.resize((sz * 2, sz * 2), Image.LANCZOS).save(os.path.join(iset, f"icon_{sz}x{sz}@2x.png"))
        subprocess.run(["iconutil", "-c", "icns", iset, "-o", os.path.join(HERE, "icon.icns")], check=True)
    print("готово:", png)


if __name__ == "__main__":
    main()
