import { expect } from "chai";
import type { providers } from "ethers";
import { BigNumber, ethers } from "ethers";
import { DeploymentRunner } from "../../src/deployment-runner";
import { InteropChainRegistrar } from "../../src/deployers/interop-chain-registrar";
import {
  getChainDiamondProxy,
  getInteropChainIds,
  getL1RpcUrl,
  getL2Chain,
  createProvider,
} from "../../src/core/utils";
import { getAbi } from "../../src/core/contracts";
import {
  getInteropRecipientAddress,
  getInteropSourceAddress,
  getInteropUnbundlerAddress,
  getInteropUnbundlerPrivateKey,
  isLiveInteropMode,
} from "../../src/core/accounts";
import {
  ANVIL_INTEROP_PROTOCOL_FEE_WEI,
  BundleStatus,
  CallStatus,
  DEFAULT_TX_GAS_LIMIT,
  FAILING_CALL_CALLDATA,
  FAILING_INTEROP_CALL_REASON,
  L2_ASSET_ROUTER_ADDR,
  L2_BRIDGEHUB_ADDR,
  L2_INTEROP_HANDLER_ADDR,
  UNBUNDLING_FEATURE,
} from "../../src/core/const";
import { encodeEvmAddress, encodeEvmChainAddress } from "../../src/helpers/erc7930";
import {
  sendInteropBundle,
  executeBundle,
  simulateExecuteBundle,
  simulateUnbundleBundle,
  verifyBundle,
  unbundleBundle,
  getBundleStatus,
  getCallStatus,
  interopCallValueAttr,
  indirectCallAttr,
  executionAddressAttr,
  unbundlerAddressAttr,
  getTokenTransferData,
  getInteropProtocolFee,
  setInteropProtocolFee,
  snapshotAccumulatedProtocolFees,
  expectAccumulatedProtocolFeeDelta,
  deployRevertingContract,
  deployDummyInteropRecipient,
  getInteropExecutionData,
  registerL2NativeTokenIfNeeded,
} from "../../src/helpers/interop-helpers";
import type { CallStarter, InteropSendResult } from "../../src/helpers/interop-helpers";
import {
  captureBalance,
  expectNativeSpend,
  getNativeBalance,
  getTokenBalance,
  approveTokenForNtv,
  getTokenAddressForAsset,
  getAssetIdForToken,
  expectBalanceDelta,
  expectRevert,
  customError,
  randomBigNumber,
} from "../../src/helpers/balance-helpers";

const ANVIL_INTEROP_PROTOCOL_FEE = BigNumber.from(ANVIL_INTEROP_PROTOCOL_FEE_WEI);

/**
 * 09 - Interop Unbundle (verifyBundle / unbundleBundle)
 *
 * Tests the non-atomic recovery flow for bundles that contain a failing call.
 * The suite verifies that bundles can be verified, selectively unbundled across
 * multiple rounds, and enforced by unbundlerAddress / call-status rules while
 * still delivering successful base-token and ERC20 transfers.
 *
 * The destination's Unbundling feature starts off and the first two tests turn it on through L1, see
 * {protocol-docs/chain-features.md#features-sent-to-l2}. Live mode skips them, and the suite when it is off.
 *
 * Topology: interopChainIds[0] = source, interopChainIds[1] = destination
 */
describe("09 - Interop Unbundle (failing calls)", function () {
  this.timeout(0);

  const runner = new DeploymentRunner();
  let state: ReturnType<typeof runner.loadState>;
  let interopChainIds: number[];

  // Chain topology: source = interopChainIds[0], destination = interopChainIds[1]
  let sourceChainId: number;
  let destChainId: number;
  let sourceProvider: providers.JsonRpcProvider;
  let destProvider: providers.JsonRpcProvider;
  let destBridgehub: ethers.Contract;
  let registrar: InteropChainRegistrar;

  // Randomized per-test amount ranges
  const BASE_AMOUNT_MIN = ethers.utils.parseUnits("10", "gwei");
  const BASE_AMOUNT_MAX = ethers.utils.parseUnits("1000", "gwei");
  const TOKEN_AMOUNT_MIN = ethers.utils.parseUnits("1", 18);
  const TOKEN_AMOUNT_MAX = ethers.utils.parseUnits("10", 18);

  // Token info
  let sourceTokenAddress: string;
  let sourceAssetId: string;

  // Protocol fee
  let interopFee: BigNumber;

  // DummyInteropRecipient on dest chain for direct calls
  let dummyRecipient: string;
  // Contract that always reverts (for failing call tests)
  let failingContract: string;

  async function currentInteropFee(): Promise<BigNumber> {
    interopFee = await getInteropProtocolFee(sourceProvider);
    return interopFee;
  }

  before(async function () {
    state = runner.loadState();
    if (!state.chains || !state.l1Addresses || !state.chainAddresses || !state.testTokens) {
      throw new Error("Deployment state incomplete. Run setup first.");
    }
    interopChainIds = getInteropChainIds(state.chains.config);
    if (interopChainIds.length < 2) {
      throw new Error("Need at least 2 interop chains for unbundle tests");
    }

    sourceChainId = interopChainIds[0];
    destChainId = interopChainIds[1];

    const sourceChain = getL2Chain(state.chains, sourceChainId);
    const destChain = getL2Chain(state.chains, destChainId);
    sourceProvider = createProvider(sourceChain.rpcUrl);
    destProvider = createProvider(destChain.rpcUrl);
    destBridgehub = new ethers.Contract(L2_BRIDGEHUB_ADDR, getAbi("L2Bridgehub"), destProvider);
    registrar = new InteropChainRegistrar(getL1RpcUrl(state), state.l1Addresses);

    if (isLiveInteropMode() && !(await destBridgehub.isChainFeatureEnabled(UNBUNDLING_FEATURE))) {
      console.warn(`   ⚠️ Unbundling is not enabled for chain ${destChainId}; skipping the unbundle tests`);
      this.skip();
    }

    if (!isLiveInteropMode()) {
      await setInteropProtocolFee(sourceProvider, ANVIL_INTEROP_PROTOCOL_FEE);
    }

    sourceTokenAddress = state.testTokens[sourceChainId];
    // The pre-generated states carry no NTV registrations (the balance-migration setup
    // that used to register test tokens was removed), so register on demand.
    await registerL2NativeTokenIfNeeded(sourceProvider, sourceTokenAddress);
    sourceAssetId = await getAssetIdForToken(sourceProvider, sourceTokenAddress);

    if (getInteropSourceAddress().toLowerCase() === getInteropUnbundlerAddress().toLowerCase()) {
      throw new Error("Unbundle tests require a distinct unbundler private key");
    }

    // Deploy DummyInteropRecipient on destination chain for direct-call bundles
    dummyRecipient = await deployDummyInteropRecipient(destProvider);
    console.log(`   DummyInteropRecipient: ${dummyRecipient}`);

    // Deploy a contract that always reverts (for failing call tests)
    failingContract = await deployRevertingContract(destProvider);
    console.log(`   Reverting contract: ${failingContract}`);

    // Get protocol fee
    interopFee = await getInteropProtocolFee(sourceProvider);
    console.log(`   Interop protocol fee: ${interopFee.toString()}`);
  });

  /**
   * Build the 3 call starters used for bundles:
   *   Call 0: direct value transfer to dummyRecipient
   *   Call 1: call to contract that always reverts (WILL FAIL)
   *   Call 2: indirect ERC20 token transfer via asset router
   */
  function buildCallStarters(baseAmount: BigNumber, tokenAmount: BigNumber): CallStarter[] {
    const call0: CallStarter = {
      to: encodeEvmAddress(dummyRecipient),
      data: "0x",
      callAttributes: [interopCallValueAttr(baseAmount)],
    };

    const call1: CallStarter = {
      to: encodeEvmAddress(failingContract),
      data: FAILING_CALL_CALLDATA,
      callAttributes: [interopCallValueAttr(BigNumber.from(0))],
    };

    const tokenTransferData = getTokenTransferData(sourceAssetId, tokenAmount, getInteropRecipientAddress());
    const call2: CallStarter = {
      to: encodeEvmAddress(L2_ASSET_ROUTER_ADDR),
      data: tokenTransferData,
      callAttributes: [indirectCallAttr(), interopCallValueAttr(BigNumber.from(0))],
    };

    return [call0, call1, call2];
  }

  /**
   * Send a fresh bundle with the 3 call starters and return its data.
   * Approves tokens, pays the protocol fee, and sends the bundle.
   */
  async function sendAndPrepareBundle(opts: { withUnbundlerAddress?: boolean }): Promise<{
    sendResult: InteropSendResult;
    bundleData: string;
    bundleHash: string;
    baseAmount: BigNumber;
    tokenAmount: BigNumber;
  }> {
    const baseAmount = randomBigNumber(BASE_AMOUNT_MIN, BASE_AMOUNT_MAX);
    const tokenAmount = randomBigNumber(TOKEN_AMOUNT_MIN, TOKEN_AMOUNT_MAX);
    await approveTokenForNtv(sourceProvider, sourceTokenAddress, tokenAmount);

    const callStarters = buildCallStarters(baseAmount, tokenAmount);
    const interopFee = await currentInteropFee();
    const valuePerBundle = baseAmount.add(interopFee.mul(callStarters.length));

    const bundleAttributes = [executionAddressAttr(getInteropSourceAddress())];
    if (opts.withUnbundlerAddress) {
      bundleAttributes.push(unbundlerAddressAttr(getInteropUnbundlerAddress()));
    }

    const protocolFeesBefore = !isLiveInteropMode() ? await snapshotAccumulatedProtocolFees(sourceProvider) : undefined;
    const senderBefore = await captureBalance(sourceProvider, sourceTokenAddress);
    const result = await sendInteropBundle({
      sourceProvider,
      destinationChainId: destChainId,
      callStarters,
      bundleAttributes,
      value: valuePerBundle,
    });

    const senderAfter = await captureBalance(sourceProvider, sourceTokenAddress);
    expectNativeSpend(senderBefore, senderAfter, valuePerBundle, result.receipt, "failing bundle sender");
    expectBalanceDelta(senderBefore.token!, senderAfter.token!, tokenAmount.mul(-1), "failing bundle sender token");

    if (protocolFeesBefore) {
      await expectAccumulatedProtocolFeeDelta(
        sourceProvider,
        protocolFeesBefore,
        result.receipt,
        interopFee.mul(callStarters.length),
        "failing bundle"
      );
    }

    return {
      sendResult: result,
      bundleData: result.bundleData,
      bundleHash: result.bundleHash,
      baseAmount,
      tokenAmount,
    };
  }

  async function expectCallStatuses(
    provider: providers.JsonRpcProvider,
    bundleHash: string,
    expectedStatuses: CallStatus[],
    context: string
  ): Promise<void> {
    const actualStatuses = await Promise.all(
      expectedStatuses.map((_, index) => getCallStatus(provider, bundleHash, index))
    );

    expectedStatuses.forEach((expectedStatus, index) => {
      expect(actualStatuses[index], `${context}: call ${index}`).to.equal(expectedStatus);
    });
  }

  async function executeOrSimulateFailingBundle(sendResult: InteropSendResult): Promise<unknown> {
    if (isLiveInteropMode()) {
      return simulateExecuteBundle(destProvider, sendResult, sourceChainId);
    }
    return executeBundle(destProvider, sendResult.bundleData, sourceChainId);
  }

  /** The bundle verified while Unbundling is off, which the next test unbundles once it is on. */
  let bundleHeldWhileOff: { bundleData: string; bundleHash: string } | undefined;

  it("Cannot unbundle while the destination chain's Unbundling feature is off", async function () {
    if (isLiveInteropMode()) {
      this.skip();
    }
    expect(await destBridgehub.isChainFeatureEnabled(UNBUNDLING_FEATURE), "Unbundling is off by default").to.be.false;

    const { bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });
    await verifyBundle(destProvider, bundleData, sourceChainId);

    const callStatuses = [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed];
    await expectRevert(
      () => simulateUnbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey()),
      "unbundle while Unbundling is off",
      customError("L2InteropHandler", "ChainFeatureNotEnabled(bytes32)", [UNBUNDLING_FEATURE]),
      destProvider
    );
    expect(await getBundleStatus(destProvider, bundleHash), "bundle stays verified").to.equal(BundleStatus.Verified);
    bundleHeldWhileOff = { bundleData, bundleHash };
  });

  it("Can unbundle once L1 enables Unbundling for the destination chain", async function () {
    if (isLiveInteropMode()) {
      this.skip();
    }
    await registrar.setL2ChainFeatureEnabled(
      destChainId,
      UNBUNDLING_FEATURE,
      true,
      getChainDiamondProxy(state.chainAddresses!, destChainId),
      destProvider
    );

    const { bundleData, bundleHash } = bundleHeldWhileOff!;
    const callStatuses = [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed];
    await unbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey());
    expect(await getBundleStatus(destProvider, bundleHash), "bundle status").to.equal(BundleStatus.Unbundled);
    await expectCallStatuses(destProvider, bundleHash, callStatuses, "unbundled once enabled");
  });

  it("Cannot unbundle a non-verified bundle", async () => {
    const { bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    const callStatuses = [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed];
    await expectRevert(
      () => simulateUnbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey()),
      "unbundle non-verified bundle",
      customError("L2InteropHandler", "CanNotUnbundle(bytes32)", [bundleHash]),
      destProvider
    );
  });

  it("Can verify a bundle", async () => {
    const { sendResult, bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    // First, simulate atomic executeBundle - should revert because call 1 will fail.
    await expectRevert(
      () => executeOrSimulateFailingBundle(sendResult),
      "executeBundle with failing call",
      FAILING_INTEROP_CALL_REASON,
      destProvider
    );

    // Now call verifyBundle - should succeed
    const verifyReceipt = await verifyBundle(destProvider, bundleData, sourceChainId);
    console.log(`   verifyBundle tx: ${verifyReceipt.transactionHash}`);

    // Check bundleStatus == BundleStatus.Verified (1)
    const status = await getBundleStatus(destProvider, bundleHash);
    console.log(`   Bundle status after verify: ${status}`);
    expect(status, "Bundle should be in Verified status").to.equal(BundleStatus.Verified);
  });

  it("Cannot unbundle from the wrong unbundler address", async () => {
    const { bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    // Verify the bundle first so we can attempt unbundle
    await verifyBundle(destProvider, bundleData, sourceChainId);

    // Use the default signer, not the designated unbundler.
    const callStatuses = [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed];
    await expectRevert(
      () => simulateUnbundleBundle(destProvider, bundleData, callStatuses),
      "unbundle from wrong address",
      customError("L2InteropHandler", "UnbundlingNotAllowed(bytes32,bytes,bytes)", [
        bundleHash,
        encodeEvmChainAddress(getInteropSourceAddress(), destChainId),
        encodeEvmAddress(getInteropUnbundlerAddress()),
      ]),
      destProvider
    );
  });

  it("Cannot unbundle a failing call", async () => {
    const { bundleData } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    // Verify the bundle first
    await verifyBundle(destProvider, bundleData, sourceChainId);

    // Trying to mark the failing call (index 1) as Executed should revert
    const callStatuses = [CallStatus.Unprocessed, CallStatus.Executed, CallStatus.Unprocessed];
    await expectRevert(
      () => unbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey()),
      "execute a failing call",
      FAILING_INTEROP_CALL_REASON,
      destProvider
    );
  });

  it("Can unbundle from the destination chain", async () => {
    const { bundleData, bundleHash, baseAmount, tokenAmount } = await sendAndPrepareBundle({
      withUnbundlerAddress: true,
    });

    // Verify the bundle first
    await verifyBundle(destProvider, bundleData, sourceChainId);

    // Resolve destination token address
    let destTokenAddress = await getTokenAddressForAsset(destProvider, sourceAssetId);

    // ── Round 1: [Unprocessed, Cancelled, Executed] ──
    // This executes call 2 (token transfer) and cancels call 1 (failing)
    const round1Statuses = [CallStatus.Unprocessed, CallStatus.Cancelled, CallStatus.Executed];

    // Capture token balance before round 1
    const tokenBalanceBefore = await getTokenBalance(destProvider, destTokenAddress, getInteropRecipientAddress());

    await unbundleBundle(destProvider, bundleData, round1Statuses, getInteropUnbundlerPrivateKey());

    // Re-resolve token address (NTV may have deployed bridged token during unbundle)
    destTokenAddress = await getTokenAddressForAsset(destProvider, sourceAssetId);

    // Check bundleStatus == BundleStatus.Unbundled (3)
    const statusAfterRound1 = await getBundleStatus(destProvider, bundleHash);
    expect(statusAfterRound1, "Bundle should be in Unbundled status after round 1").to.equal(BundleStatus.Unbundled);

    await expectCallStatuses(destProvider, bundleHash, round1Statuses, "after round 1");

    // Check token recipient got the token amount
    const tokenBalanceAfter = await getTokenBalance(destProvider, destTokenAddress, getInteropRecipientAddress());
    expectBalanceDelta(tokenBalanceBefore, tokenBalanceAfter, tokenAmount, "round 1: recipient token");

    // ── Round 2: [Executed, Unprocessed, Unprocessed] ──
    // This executes call 0 (direct value transfer). Already-processed calls are Unprocessed (skip).
    const round2Statuses = [CallStatus.Executed, CallStatus.Unprocessed, CallStatus.Unprocessed];

    // Capture base balance before round 2
    const baseBalanceBefore = await getNativeBalance(destProvider, dummyRecipient);

    await unbundleBundle(destProvider, bundleData, round2Statuses, getInteropUnbundlerPrivateKey());

    // Check bundleStatus still == Unbundled
    const statusAfterRound2 = await getBundleStatus(destProvider, bundleHash);
    expect(statusAfterRound2, "Bundle should remain in Unbundled status after round 2").to.equal(
      BundleStatus.Unbundled
    );

    await expectCallStatuses(
      destProvider,
      bundleHash,
      [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed],
      "after round 2"
    );

    // Check base recipient got the base amount
    const baseBalanceAfter = await getNativeBalance(destProvider, dummyRecipient);
    expectBalanceDelta(baseBalanceBefore, baseBalanceAfter, baseAmount, "round 2: recipient native");
  });

  it("Cannot unbundle a processed call", async () => {
    // Send, verify, and fully unbundle a bundle, then try to re-execute
    const { bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    await verifyBundle(destProvider, bundleData, sourceChainId);

    // Unbundle round 1: execute calls 0 and 2, cancel call 1
    await unbundleBundle(
      destProvider,
      bundleData,
      [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed],
      getInteropUnbundlerPrivateKey()
    );

    await expectCallStatuses(
      destProvider,
      bundleHash,
      [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed],
      "after full unbundle"
    );

    // Trying to re-execute already-processed calls should revert
    const callStatuses = [CallStatus.Executed, CallStatus.Unprocessed, CallStatus.Executed];
    await expectRevert(
      () => simulateUnbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey()),
      "re-execute processed calls",
      customError("L2InteropHandler", "CallNotExecutable(bytes32,uint256)", [bundleHash, 0]),
      destProvider
    );
  });

  it("Cannot unbundle a cancelled call", async () => {
    // Send, verify, and partially unbundle (cancel call 1), then try to execute it
    const { bundleData, bundleHash } = await sendAndPrepareBundle({ withUnbundlerAddress: true });

    await verifyBundle(destProvider, bundleData, sourceChainId);

    // Unbundle: cancel call 1, leave 0 and 2 unprocessed
    await unbundleBundle(
      destProvider,
      bundleData,
      [CallStatus.Unprocessed, CallStatus.Cancelled, CallStatus.Unprocessed],
      getInteropUnbundlerPrivateKey()
    );

    await expectCallStatuses(
      destProvider,
      bundleHash,
      [CallStatus.Unprocessed, CallStatus.Cancelled, CallStatus.Unprocessed],
      "after cancelling call 1"
    );

    // Trying to execute a cancelled call (index 1) should revert
    const callStatuses = [CallStatus.Unprocessed, CallStatus.Executed, CallStatus.Unprocessed];
    await expectRevert(
      () => simulateUnbundleBundle(destProvider, bundleData, callStatuses, getInteropUnbundlerPrivateKey()),
      "execute a cancelled call",
      customError("L2InteropHandler", "CallNotExecutable(bytes32,uint256)", [bundleHash, 1]),
      destProvider
    );
  });

  it("Can send an unbundling bundle from the source chain", async () => {
    const { sendResult, bundleHash, baseAmount, tokenAmount } = await sendAndPrepareBundle({});

    // Simulate atomic executeBundle first - should revert (failing call).
    await expectRevert(
      () => executeOrSimulateFailingBundle(sendResult),
      "executeBundle with failing call",
      FAILING_INTEROP_CALL_REASON,
      destProvider
    );

    // Build the final call statuses: execute calls 0 and 2, cancel call 1
    const finalCallStatuses = [CallStatus.Executed, CallStatus.Cancelled, CallStatus.Executed];

    const executionData = await getInteropExecutionData(destProvider, sendResult, sourceChainId);

    // Create a NEW bundle from the source chain that contains 2 calls to L2_INTEROP_HANDLER_ADDR
    const interopHandlerIface = new ethers.utils.Interface(getAbi("L2InteropHandler"));

    // Call 1: verifyAtomicBundle(bundleData, proof)
    const verifyCalldata = interopHandlerIface.encodeFunctionData("verifyAtomicBundle", [
      executionData.bundleData,
      executionData.proof,
    ]);

    // Call 2: unbundleBundle(bundleData, finalCallStatuses)
    const unbundleCalldata = interopHandlerIface.encodeFunctionData("unbundleBundle", [
      executionData.bundleData,
      finalCallStatuses,
    ]);

    const metaCallStarters: CallStarter[] = [
      {
        to: encodeEvmAddress(L2_INTEROP_HANDLER_ADDR),
        data: verifyCalldata,
        callAttributes: [interopCallValueAttr(BigNumber.from(0))],
      },
      {
        to: encodeEvmAddress(L2_INTEROP_HANDLER_ADDR),
        data: unbundleCalldata,
        callAttributes: [interopCallValueAttr(BigNumber.from(0))],
      },
    ];

    const metaBundleAttributes = [executionAddressAttr(getInteropSourceAddress())];

    // Resolve destination token address
    let destTokenAddress = await getTokenAddressForAsset(destProvider, sourceAssetId);

    // Capture balances before execution
    const baseBalanceBefore = await getNativeBalance(destProvider, dummyRecipient);
    const tokenBalanceBefore = await getTokenBalance(destProvider, destTokenAddress, getInteropRecipientAddress());

    // Send the meta-bundle from source chain
    const interopFee = await currentInteropFee();
    const metaResult = await sendInteropBundle({
      sourceProvider,
      destinationChainId: destChainId,
      callStarters: metaCallStarters,
      bundleAttributes: metaBundleAttributes,
      value: interopFee.mul(2),
      gasLimit: DEFAULT_TX_GAS_LIMIT,
    });

    console.log(`   Meta-bundle source tx: ${metaResult.txHash}`);

    // Execute the meta-bundle on the destination chain
    await executeBundle(destProvider, metaResult.bundleData, sourceChainId);

    // Check bundle status after meta-bundle execution
    const statusB = await getBundleStatus(destProvider, bundleHash);
    expect(statusB, "Bundle should be in Unbundled status after meta-bundle").to.equal(BundleStatus.Unbundled);

    // Check balance deltas
    destTokenAddress = await getTokenAddressForAsset(destProvider, sourceAssetId);
    expect(destTokenAddress, "bridged token should be deployed by the meta-bundle").to.not.equal(
      ethers.constants.AddressZero
    );
    const baseBalanceAfter = await getNativeBalance(destProvider, dummyRecipient);
    const tokenBalanceAfter = await getTokenBalance(destProvider, destTokenAddress, getInteropRecipientAddress());

    expectBalanceDelta(baseBalanceBefore, baseBalanceAfter, baseAmount, "meta-bundle: recipient native");
    expectBalanceDelta(tokenBalanceBefore, tokenBalanceAfter, tokenAmount, "meta-bundle: recipient token");

    await expectCallStatuses(destProvider, bundleHash, finalCallStatuses, "after meta-bundle");
  });
});
