// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/AuditMarket.sol";

contract Deploy is Script {
    // Base Mainnet addresses
    address constant USDC          = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant EVALUATOR     = 0x353bE31Ca31cc1975Ac8A343a1f962CF9074066C; // UMAEvaluator (fixed OOv3)
    address constant OO_V3         = 0x2aBf1Bd76655de80eDB3086114315Eec75AF500c; // UMA OOv3 mainnet
    address constant FEE_COLLECTOR = 0x02293c95347e7D61f267C3df62C05570cfe5A3fc;

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(deployerKey);

        AuditMarket market = new AuditMarket(
            USDC,
            EVALUATOR,
            OO_V3,
            FEE_COLLECTOR
        );

        vm.stopBroadcast();
        console.log("AuditMarket deployed at:", address(market));
    }
}
