module "ui_app_demo"
version "0.1.0"

[app]
name = "UiAppDemo"
bundle_id = "dev.tsukuyomi.uiappdemo"
version = "0.1.0"
entry = "main.tky"
targets = ["web", "macos", "linux", "ios", "android", "tui", "headless"]
assets = ["assets/theme.css"]

[app.window]
width = 1024
height = 640
title = "Tsukuyomi UI App Demo"
