"""Draw the hand-traced cast-shadow reference mattes for the four local photos."""
from pathlib import Path
import sys
import cv2 as cv
import numpy as np

# Coordinates measured against the supplied, orientation-applied 1280 px JPEGs.
POLYGONS = {
    "bois": [(80, 907), (159, 683), (259, 482), (341, 357), (437, 387), (776, 886),
             (733, 1047), (715, 1128), (639, 1167), (550, 1165), (371, 1096), (199, 1019), (89, 970)],
    "galets": [(143, 805), (196, 722), (299, 665), (792, 770), (833, 857), (704, 922),
               (493, 970), (321, 935), (189, 896)],
    "briques": [(673, 421), (744, 433), (843, 461), (920, 523), (988, 584), (1013, 665),
                (1020, 914), (1006, 1026), (936, 1063), (797, 1082), (621, 1065),
                (427, 1111), (358, 1092), (388, 1031), (670, 983)],
    "beton": [(500, 129), (564, 141), (654, 220), (727, 312), (816, 429), (970, 706),
              (1044, 828), (966, 914), (685, 1022), (396, 1146), (204, 1214), (86, 1181),
              (107, 1112), (183, 990), (96, 850), (142, 752), (239, 678), (378, 576),
              (623, 515), (661, 432), (591, 302), (535, 200)]
}
for scene, polygon in POLYGONS.items():
    folder = Path(sys.argv[1]) / scene
    source = cv.imread(str(folder / "input.jpg"))
    if source is None or source.shape[0] != 1280:
        raise ValueError(f"{scene}: expected original photograph at 1280 px high")
    mask = np.zeros(source.shape[:2], np.uint8)
    cv.fillPoly(mask, [np.asarray(polygon, dtype=np.int32)], 255)
    cv.imwrite(str(folder / "manual-shadow.png"), mask)
