// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// The deployer runs with --broadcast. Input: deploy/manifest.json (never modified). chipId comes from env CHIP_ID,
// else from manifest.json. Output: deploy/manifest.out.json (address, codehash, block).
//   dry run: CHIP_ID=<id> forge script script/DeployOutguardXG2.s.sol --fork-url xlayer

import {Script, console2} from "forge-std/Script.sol";
import {OutguardXG2} from "../src/OutguardXG2.sol";
import {Manifest, ManifestCheck} from "./ManifestCheck.sol";

contract DeployOutguardXG2 is Script {
    function run() external returns (OutguardXG2 g) {
        Manifest memory m = ManifestCheck.load("deploy/manifest.json");
        // "a deploy needs the chip id" -> reads m.chipId -> revert ChipIdMissing
        // -> neither env nor manifest has it (NO_CHIP) => revert ; CHIP_ID=4 => ok
        if (m.chipId == ManifestCheck.NO_CHIP) revert ManifestCheck.ChipIdMissing();

        // probes run here, BEFORE broadcasting: they are never sent
        ManifestCheck.check(m);

        vm.startBroadcast();
        g = new OutguardXG2(m.proc, m.beacon, m.chipId, m.evalGas, m.settleReserve);
        vm.stopBroadcast();

        ManifestCheck.postDeploy(g, m);

        string memory k = "out";
        vm.serializeAddress(k, "outguardxG2", address(g));
        vm.serializeBytes32(k, "codehash", address(g).codehash);
        vm.serializeUint(k, "chipId", m.chipId);
        string memory out = vm.serializeUint(k, "block", block.number);
        vm.writeJson(out, "deploy/manifest.out.json");
        console2.log("OutguardXG2", address(g));
    }
}
