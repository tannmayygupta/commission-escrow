// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {CommissionEscrow} from "../src/CommissionEscrow.sol";

/// @notice Deploys CommissionEscrow to Base Sepolia. Admin and arbiter both default to the
///         deployer unless ADMIN_ADDRESS / ARBITER_ADDRESS are set in the environment.
contract DeployCommissionEscrow is Script {
    function run() external returns (CommissionEscrow escrow) {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        address admin = vm.envOr("ADMIN_ADDRESS", deployer);
        address arbiter = vm.envOr("ARBITER_ADDRESS", deployer);

        vm.startBroadcast(deployerKey);
        escrow = new CommissionEscrow(admin, arbiter);
        vm.stopBroadcast();

        console2.log("CommissionEscrow deployed at:", address(escrow));
        console2.log("Admin:", admin);
        console2.log("Arbiter:", arbiter);
    }
}
