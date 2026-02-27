const { ethers } = require("hardhat");

async function main() {
    // 1. 获取部署人员的钱包账户 (Hardhat 在本地环境中会默认提供 20 个带有测试 ETH 的账户)
    const [deployer] = await ethers.getSigners();

    console.log("=========================================================");
    console.log("🚀 正在使用账户部署合约:", deployer.address);
    console.log("💰 账户初始余额:", (await deployer.getBalance()).toString());
    console.log("=========================================================\n");

    // ---------------------------------------------------------
    // 步骤 A: 部署预言机 (数据网关)
    // 这里为了演示全流程，假设我们也要部署预言机合约。
    // 在真实生产环境中，如果使用 Chainlink，这里直接填入官方给的地址即可。
    // ---------------------------------------------------------
    console.log("▶️  开始部署 BscPledgeOracle 预言机...");
    // 假设你在 contracts/pledge/ 下有一个 BscPledgeOracle 合约
    const Oracle = await ethers.getContractFactory("BscPledgeOracle");
    const oracle = await Oracle.deploy();
    await oracle.deployed(); // 等待合约部署交易被打包进区块
    console.log("✅ Oracle 预言机已成功部署到地址:", oracle.address);


    // ---------------------------------------------------------
    // 步骤 B: 部署核心质押借贷池 (PledgePool)
    // ---------------------------------------------------------
    console.log("\n▶️  开始部署 PledgePool 核心借贷池...");
    const PledgePool = await ethers.getContractFactory("PledgePool");
    const pledgePool = await PledgePool.deploy();
    await pledgePool.deployed();
    console.log("✅ PledgePool 已成功部署到地址:", pledgePool.address);


    // ---------------------------------------------------------
    // 步骤 C: 初始化系统配置 (相当于后端的系统参数初始化)
    // 调用我们在合约里写的 onlyOwner 方法 setConfig
    // ---------------------------------------------------------
    console.log("\n▶️  开始初始化系统参数...");
    const mortgageRate = 70; // 设定全局抵押率为 70%

    // 发起调用智能合约状态的写操作交易
    const tx = await pledgePool.setConfig(oracle.address, mortgageRate);
    await tx.wait(); // 等待这笔设置参数的交易被成功打包

    console.log("✅ 系统参数初始化成功！");
    console.log(`   - 绑定的预言机路由: ${oracle.address}`);
    console.log(`   - 当前全局抵押率: ${mortgageRate}%`);

    console.log("\n🎉 所有合约部署及初始化完毕！");
}

// 推荐的 Hardhat 异步执行模式
main()
    .then(() => process.exit(0))
    .catch((error) => {
        console.error("❌ 部署过程中发生错误:", error);
        process.exit(1);
    });