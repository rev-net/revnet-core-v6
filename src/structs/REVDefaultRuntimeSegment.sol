// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IREVRuntime} from "../interfaces/IREVRuntime.sol";

/// @notice A segment of the default-runtime history. Each segment pins the outgoing default to the range of project
/// IDs that were created while it was active, so changing the default does not retroactively re-route that cohort.
/// @custom:member minProjectIdExclusive The threshold that was active when this segment's runtime first became the
/// default. The runtime applies to project IDs strictly greater than this value.
/// @custom:member maxProjectId The threshold that was set when this segment's runtime was overwritten. The runtime
/// applies to project IDs less than or equal to this value.
/// @custom:member runtime The default runtime that was active for project IDs in
/// `(minProjectIdExclusive, maxProjectId]`.
struct REVDefaultRuntimeSegment {
    uint256 minProjectIdExclusive;
    uint256 maxProjectId;
    IREVRuntime runtime;
}
