"""Deterministic, local fixtures with known clean RGB, object and shadow mattes."""
from pathlib import Path
import argparse
import cv2 as cv
import numpy as np

CASES = ('tree-sky-grass', 'uniform', 'armchair', 'handbag-linen', 'paper-bag-wood',
         'bag-pebbles', 'antique-tiles', 'concrete', 'backpack-bricks', 'thin-openings',
         'long-diffuse-shadow', 'mixed-materials')


def fixtures(root):
    height, width = 512, 768
    y, x = np.indices((height, width), dtype=np.float32)
    rng = np.random.default_rng(4519)
    detail = rng.normal(0, 0.020, x.shape).astype(np.float32)
    clouds = cv.resize(rng.normal(0, 1, (12, 16)).astype(np.float32), (width, height), interpolation=cv.INTER_CUBIC)
    fine = detail * 0.45
    for index, name in enumerate(CASES):
        base = np.full((height, width, 3), (0.62, 0.52, 0.41), np.float32)
        texture = fine
        if index == 0:
            base[:310] = (0.36, 0.59, 0.80)
            base[310:] = (0.24, 0.45, 0.17)
            texture = np.where(y < 310, clouds * 0.03, fine * 3 + np.sin(x * 1.3) * .022)
        elif index == 1:
            base[:] = (.57, .55, .50)
        elif index in (2, 11):
            base[:215] = (.72, .52, .31)
            base[215:385] = (.61, .095, .125)
            base[385:] = (.37, .37, .38)
            texture = np.where(y < 215, fine + np.sin((y + clouds * 9) * 1.3) * .035,
                               fine * 2 + clouds * .014)
            cv.line(base, (30, 430), (740, 330), (.74, .74, .70), 11)
        elif index == 3:
            base[:] = (.69, .65, .56)
            texture = np.sin(y * .17 + np.sin(x * .018) * 2 + clouds * .8) * .072 + fine
        elif index == 4:
            texture = np.sin((y + x * .02 + clouds * 7) * .77) * .045 + clouds * .024 + fine
            base[:] = (.72, .53, .33)
        elif index == 5:
            base[:] = (.49, .43, .37)
            for _ in range(3100):
                pos = tuple(rng.integers((0, 0), (width, height)))
                gray = float(rng.uniform(.27, .73))
                cv.circle(base, pos, int(rng.integers(2, 9)), (gray * 1.08, gray, gray * .92), -1)
        elif index in (6, 8):
            base[:] = (.55, .29, .20)
            step_x, step_y = (54, 54) if index == 6 else (72, 32)
            offset = 0 if index == 6 else (np.floor(y / step_y) % 2) * (step_x / 2)
            mortar = ((y % step_y) < 3) | (((x + offset) % step_x) < 3)
            base[mortar] = (.73, .63, .49)
            texture = clouds * .029 + fine
        elif index in (7, 9, 10):
            base[:] = (.51, .49, .43)
            texture = clouds * (.032 if index == 7 else .013) + fine * 1.25
        clean = np.clip(base + texture[:,:,None] + (x[:,:,None]/width-.5)*.045, 0, 1)
        obj = np.zeros_like(y, dtype=np.uint8)
        center = (int(width*.43), int(height*.50))
        if index == 0:
            cv.circle(obj, (center[0],center[1]-65), 75, 255, -1)
            cv.rectangle(obj, (center[0]-8,center[1]-18), (center[0]+8,center[1]+106), 255, -1)
        elif index == 9:
            cv.ellipse(obj,center,(66,94),16,0,360,255,9)
            cv.line(obj,center,(center[0]+112,center[1]+83),255,4)
        elif index in (2,11):
            cv.ellipse(obj,center,(99 if index==2 else 123,122),-12,0,360,255,-1)
        else:
            cv.rectangle(obj,(center[0]-49,center[1]-68),(center[0]+55,center[1]+76),255,-1)
            cv.ellipse(obj,(center[0]+2,center[1]-68),(28,30),0,180,360,255,7)
        shadow = np.zeros_like(y)
        if index not in (0,1,9):
            shift = 105 if index == 10 else 44
            cv.ellipse(shadow,(center[0]+shift,center[1]+40),(shift+38,28 if index==10 else 46),-15,0,360,1,-1)
            shadow = cv.GaussianBlur(shadow,(0,0),12 if index in (3,10) else 2.4)
            shadow[shadow < .025] = 0
        obscured = clean * (1 - 0.45 * shadow[:,:,None])
        appearance = np.stack((.09 + fine, .20 + fine, .26 + fine), axis=2)
        observed = np.where(obj[:,:,None]>0, appearance, obscured)
        folder = root / name
        folder.mkdir(parents=True, exist_ok=True)
        def save_rgb(stem, image):
            srgb = np.where(image <= .0031308, image * 12.92, 1.055 * np.maximum(image,0)**(1/2.4)-.055)
            cv.imwrite(str(folder/f'{stem}.png'), np.rint(np.clip(srgb,0,1)[:,:,::-1]*255).astype(np.uint8))
        save_rgb('truth',clean)
        save_rgb('input',observed)
        cv.imwrite(str(folder/'object.png'),obj)
        cv.imwrite(str(folder/'shadow.png'),np.rint(shadow*255).astype(np.uint8))


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory',type=Path)
    fixtures(parser.parse_args().directory)
