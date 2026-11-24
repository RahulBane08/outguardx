// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";

contract CellHoldTest is Test {

    function test_CellHoldIsSafe() public pure {
        R.State memory s;
        s.hist = 9;
        s.turn = 2;
        s.pos1 = 5;
        s.pos2 = 1;
        s.pos3 = 7;
        s.w1 = 3;
        s.w3 = 1;
        s.last4Len = 2;
        s.l0 = 2;
        s.l1 = 1;
        uint256[3] memory nb = [uint256(0x10040000000000000000000000000000), 0x400000000000010000000, 0x10040000];
        (R.State memory afterTurn,, uint256[55] memory ev) =
            R.resolve(s, nb, 3, 0x164a17df069afbdfa53b944237bdee3564005328dff285518d2b88315d75399f);
        assertEq(ev[4], 0, "attempted destination");
        assertEq(ev[46], 1, "guard actually placed");
        assertEq(ev[47], 0, "guard landing room");
        assertEq(ev[8], 0, "catchers");
        assertEq(ev[9], 0, "swap catchers");
        assertEq(afterTurn.room, 0, "player ends in Cell");
        assertEq(afterTurn.catches, s.catches, "lives lost");
    }

    function test_CellLeavingCanBeIntercepted() public pure {
        R.State memory s;
        s.turn = 9;
        s.catches = 1;
        s.alert = 1;
        s.pos1 = 2;
        s.pos2 = 5;
        s.pos3 = 3;
        s.w1 = 3;
        s.w3 = 1;
        uint256[3] memory nb = [uint256(0x2010030002401020010000110121003), 0x200000002000100000000000100000002001400000020001101000101, 0x1240103];
        (R.State memory afterTurn,, uint256[55] memory ev) =
            R.resolve(s, nb, 0, 0x7636107e620a758208a722bd5d32844a3ef7051179558f4a30a551b69e480d84);
        assertEq(ev[4], 1, "attempted destination");
        assertEq(ev[43], 1, "guard actually placed");
        assertEq(ev[44], 1, "guard landing room");
        assertEq(ev[8], 1, "catchers");
        assertEq(ev[9], 0, "swap catchers");
        assertEq(afterTurn.room, 0, "player ends in Cell");
        assertEq(afterTurn.catches, s.catches + 1, "lives lost");
    }

    function test_CellLeavingCanCrossPaths() public pure {
        R.State memory s;
        s.hist = 9;
        s.turn = 4;
        s.catches = 1;
        s.alert = 1;
        s.pos1 = 9;
        s.pos2 = 1;
        s.pos3 = 5;
        s.w1 = 5;
        s.w3 = 3;
        s.last4Len = 4;
        s.l1 = 3;
        s.l2 = 2;
        s.l3 = 1;
        uint256[3] memory nb = [uint256(0x1040040000000000000000010000000), 0x400000000004010000000, 0x10040040];
        (R.State memory afterTurn,, uint256[55] memory ev) =
            R.resolve(s, nb, 0, 0x7484b959197b8342fe46d169128105a11e7e0832d4fd05d340f4d2176812fb39);
        assertEq(ev[4], 1, "attempted destination");
        assertEq(ev[46], 1, "guard actually placed");
        assertEq(ev[47], 0, "guard landing room");
        assertEq(ev[8], 2, "catchers");
        assertEq(ev[9], 2, "swap catchers");
        assertEq(afterTurn.room, 0, "player ends in Cell");
        assertEq(afterTurn.catches, s.catches + 1, "lives lost");
    }
}
