import hre from "hardhat";
import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { deployIDRPv3ForTests } from "./utils/utils";

/**
 * Allowance spends check the spender. `_update` checks the owner and the
 * recipient of a transfer, but `transferFrom` is submitted by the spender, so a
 * frozen or sanctioned spender must not be able to move a clean holder's tokens
 * through an allowance it was given earlier.
 *
 * Approvals stay ungated on purpose: a holder must always be able to revoke a
 * blocked spender with approve(spender, 0).
 */
describe("IDRP — spender checks on allowance spends", function () {
  async function deployFixture() {
    const [superAdmin, holder, spender, recipient, relayer] = await hre.ethers.getSigners();

    // superAdmin is admin, controller and depository, so it can mint and freeze directly.
    const idrp = await deployIDRPv3ForTests(superAdmin, superAdmin, superAdmin.address);

    const ListFactory = await hre.ethers.getContractFactory("SanctionsList");
    const list = await ListFactory.deploy();
    await list.waitForDeployment();
    await idrp.connect(superAdmin).setSanctionsList(await list.getAddress());

    await idrp.connect(superAdmin).mint(1_000_000n);
    await idrp.connect(superAdmin).transfer(holder.address, 100_000n);

    return { idrp, list, superAdmin, holder, spender, recipient, relayer };
  }

  type Fixture = Awaited<ReturnType<typeof deployFixture>>;

  const BLOCKS = [
    {
      name: "frozen",
      block: (f: Fixture, who: string) => f.idrp.connect(f.superAdmin).freeze(who),
      clear: (f: Fixture, who: string) => f.idrp.connect(f.superAdmin).unfreeze(who),
      expectRefused: async (f: Fixture, tx: Promise<unknown>) =>
        expect(tx).to.be.revertedWithCustomError(f.idrp, "FrozenAccount"),
    },
    {
      name: "sanctioned",
      block: (f: Fixture, who: string) => f.list.addToSanctionsList([who]),
      clear: (f: Fixture, who: string) => f.list.removeFromSanctionsList([who]),
      expectRefused: async (f: Fixture, tx: Promise<unknown>, who: string) =>
        expect(tx).to.be.revertedWithCustomError(f.idrp, "SanctionedSpender").withArgs(who),
    },
  ];

  async function signPermit(f: Fixture, value: bigint) {
    const deadline = hre.ethers.MaxUint256;
    const { chainId } = await hre.ethers.provider.getNetwork();
    const signature = hre.ethers.Signature.from(
      await f.holder.signTypedData(
        { name: "IDRP", version: "1", chainId, verifyingContract: await f.idrp.getAddress() },
        {
          Permit: [
            { name: "owner", type: "address" },
            { name: "spender", type: "address" },
            { name: "value", type: "uint256" },
            { name: "nonce", type: "uint256" },
            { name: "deadline", type: "uint256" },
          ],
        },
        {
          owner: f.holder.address,
          spender: f.spender.address,
          value,
          nonce: await f.idrp.nonces(f.holder.address),
          deadline,
        }
      )
    );
    return { deadline, signature };
  }

  it("a clean spender can still spend its allowance", async function () {
    const f = await loadFixture(deployFixture);
    await f.idrp.connect(f.holder).approve(f.spender.address, 1_000n);
    await f.idrp.connect(f.spender).transferFrom(f.holder.address, f.recipient.address, 400n);
    expect(await f.idrp.balanceOf(f.recipient.address)).to.equal(400n);
    expect(await f.idrp.allowance(f.holder.address, f.spender.address)).to.equal(600n);
  });

  for (const b of BLOCKS) {
    describe(`${b.name} spender`, function () {
      it("cannot spend a finite allowance", async function () {
        const f = await loadFixture(deployFixture);
        await f.idrp.connect(f.holder).approve(f.spender.address, 1_000n);
        await b.block(f, f.spender.address);

        await b.expectRefused(
          f,
          f.idrp.connect(f.spender).transferFrom(f.holder.address, f.recipient.address, 10n),
          f.spender.address
        );
        expect(await f.idrp.balanceOf(f.holder.address)).to.equal(100_000n);
        expect(await f.idrp.allowance(f.holder.address, f.spender.address)).to.equal(1_000n);
      });

      it("cannot spend an unlimited allowance", async function () {
        const f = await loadFixture(deployFixture);
        await f.idrp.connect(f.holder).approve(f.spender.address, hre.ethers.MaxUint256);
        await b.block(f, f.spender.address);

        await b.expectRefused(
          f,
          f.idrp.connect(f.spender).transferFrom(f.holder.address, f.recipient.address, 10n),
          f.spender.address
        );
        expect(await f.idrp.balanceOf(f.holder.address)).to.equal(100_000n);
      });

      it("the holder can still revoke it with approve(spender, 0)", async function () {
        const f = await loadFixture(deployFixture);
        await f.idrp.connect(f.holder).approve(f.spender.address, 1_000n);
        await b.block(f, f.spender.address);

        await f.idrp.connect(f.holder).approve(f.spender.address, 0n);
        expect(await f.idrp.allowance(f.holder.address, f.spender.address)).to.equal(0n);
      });

      it("can spend again once it is cleared", async function () {
        const f = await loadFixture(deployFixture);
        await f.idrp.connect(f.holder).approve(f.spender.address, 1_000n);
        await b.block(f, f.spender.address);
        await b.clear(f, f.spender.address);

        await f.idrp.connect(f.spender).transferFrom(f.holder.address, f.recipient.address, 10n);
        expect(await f.idrp.balanceOf(f.recipient.address)).to.equal(10n);
      });
    });
  }

  it("an allowance granted by permit cannot be spent by a sanctioned spender", async function () {
    const f = await loadFixture(deployFixture);
    await f.list.addToSanctionsList([f.spender.address]);

    // permit checks the freeze flag only, so the allowance is set...
    const { deadline, signature } = await signPermit(f, 500n);
    await f.idrp
      .connect(f.relayer)
      .permit(f.holder.address, f.spender.address, 500n, deadline, signature.v, signature.r, signature.s);
    expect(await f.idrp.allowance(f.holder.address, f.spender.address)).to.equal(500n);

    // ...and the spend is what is refused.
    await expect(
      f.idrp.connect(f.spender).transferFrom(f.holder.address, f.recipient.address, 10n)
    )
      .to.be.revertedWithCustomError(f.idrp, "SanctionedSpender")
      .withArgs(f.spender.address);
  });

  it("mint, burn and plain transfers are unaffected", async function () {
    const f = await loadFixture(deployFixture);
    await f.idrp.connect(f.superAdmin).mint(5n);
    await f.idrp.connect(f.superAdmin).burn(f.superAdmin.address, 5n);
    await f.idrp.connect(f.holder).transfer(f.recipient.address, 7n);
    expect(await f.idrp.balanceOf(f.recipient.address)).to.equal(7n);
  });
});
