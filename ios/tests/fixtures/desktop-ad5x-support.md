# Desktop support preview reference

For preview tests only. Never send this file to a printer.

The compressed G-code is a direct capture of desktop OrcaSlicer 2.5.4. Generate `support-reference.stl` with `scripts/make_ios_3mf_fixture.py`. Its SHA-256 is `8d77d02f9ab53a1fe67eb01be16f9f8a112ed63a1b3ad005104d0c6ef9a0114a`. Open it centered with Flashforge AD5X 0.4 nozzle, Generic PLA @Flashforge and 0.20mm Standard @FF AD5X. Turn on supports with the stock Tree (auto) choice, 30° threshold and two top interface layers. Slice the plate.

The complete reference contains 130 layers. The outer wall extrudes on all 130, from Z 0.25 to 26.05 mm. Supports run on 97 layers from Z 0.25 to 19.45 mm. Support interfaces occupy Z 19.65 and 19.85 mm. The Desktop Line Type panel reported 2.55 g of support, 0.19 g of interface and 7.10 g in total. Compare physical Z and extrusion roles. New slices include fresh timestamps and may choose different paths.

The simulator loads this file through the normal mobile G-code processor. It checks the path heights before running the UI preview and visibility checks on compact phone and tablet. A separate test slices the same model using Normal support settings, then disables supports and slices again.
