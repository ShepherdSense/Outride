# Drone detector model

`drone-yolo11n.onnx` — YOLO11n single-class `drone` detector, run
host-side by oak_bridge.py beside the on-camera COCO model (COCO has
no drone class; only this model may emit the `drone` label).

- Source: https://huggingface.co/greatkoko/drone-detection-yolo11n
  (`best.onnx`, downloaded 2026-12-15)
- License: AGPL-3.0 (Ultralytics YOLO11 base; Outride is GPLv3 —
  keep this notice with the model)
- Training data: Seraphim drone detection dataset (per model card);
  claimed mAP@50 0.958 on its test split — vendor claim, not
  independently verified. Sky/ground-camera perspectives; parked
  FPV drones in clutter may be missed (verified 2026-12-15: row of
  parked FPV quads indoors was not detected; chair false alarm at
  0.33 confidence is below the 0.35 default threshold).
- Input 640x640 letterbox, output [1,5,8400] cx/cy/w/h/conf.
