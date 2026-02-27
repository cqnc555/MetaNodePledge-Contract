// SPDX-License-Identifier: MIT
pragma solidity 0.6.12;

// 引入 OpenZeppelin 的安全组件（类似后端的拦截器/切面，用于防黑客攻击）
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/math/SafeMath.sol";

// 引入安全的代币转账工具
import "../library/SafeTransfer.sol";

interface IBscPledgeOracle {
    // 获取抵押代币相较于借出代币的价格
    function getPrice(address pledgeToken, address borrowToken) external view returns (uint256);
}


contract PledgePool is ReentrancyGuard, Ownable {
    // 开启安全数学计算，防止整数溢出 (Java里类似使用 BigDecimal 或 Math.addExact)
    using SafeMath for uint256;

    // ==========================================
    // 1. 业务状态枚举：定义池子的生命周期
    // ==========================================
    enum PoolState {
        MATCH,        // 0: 募集期
        EXECUTION,    // 1: 执行期
        FINISH,       // 2: 结束期
        LIQUIDATION   // 3: 清算期
    }

    // ==========================================
    // 2. 核心数据结构：借贷池 (对应数据库的 Pool 表)
    // ==========================================
    struct Pool {
        uint256 settleTime;       // 到期结算时间 (时间戳)
        uint256 endTime;          // 募集结束时间 (时间戳)
        uint256 interestRate;     // 固定年化利率 (由于Solidity没有小数，通常用 10000000 代表 10%)
        uint256 maxSupply;        // 最大募集资金上限
        uint256 lendSupply;       // 已经募集到了多少钱
        uint256 borrowSupply;     // 已经被借走了多少钱
        address borrowToken;      // 借出的币种地址 (比如 BUSD 的合约地址)
        address pledgeToken;      // 抵押的币种地址 (比如 BTC 的合约地址)
        uint256 spCoinId;         // 关联的权益代币ID（项目的高级玩法，后续讲）
        PoolState state;          // 当前池子的状态
    }

    // ==========================================
    // 3. 核心数据结构：借款记录 (对应数据库的 BorrowRecord 表)
    // ==========================================
    struct BorrowDetail {
        uint256 borrowAmount;     // 借出了多少钱
        uint256 pledgeAmount;     // 抵押了多少币
        bool isLiquidated;        // 是否被清算了
        bool hasRepaid;           // 是否已经还款了
    }

    // ==========================================
    // 4. 全局状态变量 (相当于全局单例缓存/数据库表)
    // ==========================================

    // 存储所有的池子: poolId => Pool对象
    mapping(uint256 => Pool) public pools;
    uint256 public poolCount; // 记录池子的总数 (自增ID)

    // 记录存款数据: poolId => (用户地址 => 存款金额)
    // 类似于 Java: Map<Long, Map<String, BigDecimal>>
    mapping(uint256 => mapping(address => uint256)) public userDeposits;

    // 记录借款数据: poolId => (用户地址 => 借款详情对象)
    mapping(uint256 => mapping(address => BorrowDetail)) public userBorrows;

    // ==========================================
    // 预言机地址与抵押率
    // ==========================================
    address public oracle;           // 预言机合约地址 (网关路由)
    uint256 public mortgageRate;     // 全局抵押率 (例如：70 代表 70%)
    uint256 public liquidationRate;     // 清算率 (例如：85 代表 85%)


    // 构造函数
    constructor() public {
        poolCount = 0;
    }



    // ==========================================
    // 5. 核心业务方法：创建池子 (类似后端的 Insert 操作)
    // ==========================================

    // 事件 (Event) 相当于后端的日志(Log)。区块链不能直接返回复杂查询，
    // 前端和 Go 后端都是通过监听这些 Event 来同步数据的。
    event CreatePool(
        uint256 indexed poolId,
        address borrowToken,
        address pledgeToken,
        uint256 settleTime,
        uint256 endTime,
        uint256 interestRate,
        uint256 maxSupply
    );

    /**
     * @dev 创建一个新的借贷池
     * onlyOwner 修饰符：类似于 Java 的 @RequiresRole("ADMIN")，只有合约所有者能调用
     */
    function createPool(
        uint256 _settleTime,
        uint256 _endTime,
        uint256 _interestRate,
        uint256 _maxSupply,
        address _borrowToken,
        address _pledgeToken,
        uint256 _spCoinId
    ) public onlyOwner {
        // 1. 业务参数校验 (Pre-conditions)
        require(_settleTime > _endTime, "Settle time must be > end time"); // 结算时间必须大于募集结束时间
        require(_endTime > block.timestamp, "End time must be > current time"); // 结束时间必须是将来的时间

        // 2. 自增主键
        poolCount = poolCount.add(1);

        // 3. 构建对象并存入 mapping (类似于 INSERT INTO pools ...)
        pools[poolCount] = Pool({
            settleTime: _settleTime,
            endTime: _endTime,
            interestRate: _interestRate,
            maxSupply: _maxSupply,
            lendSupply: 0,
            borrowSupply: 0,
            borrowToken: _borrowToken,
            pledgeToken: _pledgeToken,
            spCoinId: _spCoinId,
            state: PoolState.MATCH // 初始状态为撮合期(募集期)
        });

        // 4. 抛出事件，通知 Go 后端去抓取数据
        emit CreatePool(
            poolCount,
            _borrowToken,
            _pledgeToken,
            _settleTime,
            _endTime,
            _interestRate,
            _maxSupply
        );
    }


    // 存款事件
    event Deposit(uint256 indexed poolId, address indexed user, uint256 amount);

    /**
     * @dev 用户存入资金
     * nonReentrant 修饰符：加上这把防重入锁，防止被黑客通过循环调用掏空资金！
     */
    function deposit(uint256 poolId, uint256 amount) public nonReentrant {
        // 1. 获取池子引用 (类似于 Pool p = pools.get(poolId); 在内存中操作)
        // 使用 storage 关键字表示我们是对底层数据库的数据进行直接引用修改
        Pool storage pool = pools[poolId];

        // 2. 核心状态校验
        require(pool.state == PoolState.MATCH, "Pool is not in MATCH state"); // 必须是募集期
        require(block.timestamp < pool.endTime, "Deposit time is over"); // 不能超过募集截止时间
        require(amount > 0, "Amount must be > 0");
        require(pool.lendSupply.add(amount) <= pool.maxSupply, "Exceeds max supply"); // 不能超过池子最大募集额度

        // 3. 核心资金划转！
        // 调用 SafeTransfer 库，把用户的钱 (borrowToken, 即BUSD) 从 msg.sender (当前调用者) 划转到 address(this) (当前合约地址)
        // 注意：msg.sender 是 Solidity 全局变量，代表当前发起交易的人。
        SafeTransfer.safeTransferFrom(
            pool.borrowToken,
            msg.sender,
            address(this),
            amount
        );

        // 4. 更新数据库状态
        pool.lendSupply = pool.lendSupply.add(amount); // 池子总募集资金增加
        userDeposits[poolId][msg.sender] = userDeposits[poolId][msg.sender].add(amount); // 用户的个人存款增加

        // 5. 抛出事件
        emit Deposit(poolId, msg.sender, amount);
    }




    // 设置预言机和抵押率 (仅管理员可操作)
    function setConfig(address _oracle, uint256 _mortgageRate, uint256 _liquidationRate) public onlyOwner {
        oracle = _oracle;
        mortgageRate = _mortgageRate;
        liquidationRate = _liquidationRate;
    }


    // 借款事件记录
    event Borrow(uint256 indexed poolId, address indexed user, uint256 borrowAmount, uint256 pledgeAmount);

    /**
     * @dev 用户抵押资产借款 (核心逻辑)
     * @param poolId 池子ID
     * @param borrowAmount 想要借出的资金数量 (BUSD)
     * @param pledgeAmount 用于抵押的资产数量 (BTC)
     */
    function borrow(uint256 poolId, uint256 borrowAmount, uint256 pledgeAmount) public nonReentrant {
        Pool storage pool = pools[poolId];

        // 1. 业务前置校验 (Pre-conditions)
        require(pool.state == PoolState.EXECUTION, "Pool is not in EXECUTION state"); // 必须是执行期
        require(block.timestamp < pool.settleTime, "Borrow time is over"); // 不能超过池子结算时间
        require(borrowAmount > 0 && pledgeAmount > 0, "Amounts must be > 0");

        // 校验池子当前的“库存”是否够借
        uint256 remainSupply = pool.lendSupply.sub(pool.borrowSupply);
        require(borrowAmount <= remainSupply, "Insufficient pool balance");

        // 2. 核心数学计算：抵押物价值校验
        // 调用外部预言机接口，获取 1 个 BTC 值多少个 BUSD
        uint256 price = IBscPledgeOracle(oracle).getPrice(pool.pledgeToken, pool.borrowToken);

        // 计算抵押物总价值: 抵押数量 * 单价 (注：实际工程中这里需要处理精度 decimals 问题，在此为了教学易懂做了简化)
        uint256 pledgeValue = pledgeAmount.mul(price);

        // 计算最大可借额度 = 抵押物总价值 * 抵押率 (比如 70%)
        uint256 maxBorrowAmount = pledgeValue.mul(mortgageRate).div(100);

        // 如果想借的钱超过了抵押物能支撑的最大额度，直接拦截！
        require(borrowAmount <= maxBorrowAmount, "Pledge value is not enough");

        // 3. 核心资产划转 (原子操作，一进一出)
        // 3.1 进：将借款人的 BTC 扣减并转入当前合约作为抵押物锁定
        SafeTransfer.safeTransferFrom(pool.pledgeToken, msg.sender, address(this), pledgeAmount);

        // 3.2 出：将合约账上的 BUSD 转给借款人
        SafeTransfer.safeTransfer(pool.borrowToken, msg.sender, borrowAmount);

        // 4. 更新数据库状态
        pool.borrowSupply = pool.borrowSupply.add(borrowAmount); // 更新池子已借出总量

        BorrowDetail storage detail = userBorrows[poolId][msg.sender];
        detail.borrowAmount = detail.borrowAmount.add(borrowAmount); // 累加用户的借出负债
        detail.pledgeAmount = detail.pledgeAmount.add(pledgeAmount); // 累加用户的抵押资产
        detail.hasRepaid = false;
        detail.isLiquidated = false;

        // 5. 抛出借款事件，Go后端会监听到这个事件去更新借款人看板
        emit Borrow(poolId, msg.sender, borrowAmount, pledgeAmount);
    }


    // ==========================================
    // 6. 核心业务方法：借款人还款
    // ==========================================

    // 记录还款事件，包含本金和产生的利息
    event Repay(uint256 indexed poolId, address indexed user, uint256 borrowAmount, uint256 interest, uint256 pledgeAmount);

    /**
     * @dev 借款人主动还款 (赎回抵押物)
     * @param poolId 池子ID
     */
    function repay(uint256 poolId) public nonReentrant {
        Pool storage pool = pools[poolId];
        BorrowDetail storage detail = userBorrows[poolId][msg.sender];

        // 1. 业务前置校验 (Pre-conditions)
        require(detail.borrowAmount > 0, "No borrow record"); // 必须有借款记录
        require(!detail.hasRepaid, "Already repaid");         // 防御校验：不能重复还款
        require(!detail.isLiquidated, "Already liquidated");  // 防御校验：如果已经被清算人“抄底”了，就不能再还款了

        // 2. 核心数学计算：计算利息 (Interest)
        // 商业公式：利息 = 本金 * 年化利率 * (借款时长 / 365天)
        uint256 borrowDuration = pool.settleTime.sub(pool.endTime); // 借款总时长（秒）
        uint256 yearInSeconds = 365 days; // Solidity 内置了时间单位，365 days 会自动转为秒数

        // 数学精度处理：
        // 假设池子的 interestRate 传入的是 10，代表 10%
        // 在实际生产中，为了防精度丢失，通常会放大 10^8 或 10^18 倍。这里为了教学保持最直观的公式。
        uint256 interest = detail.borrowAmount
            .mul(pool.interestRate)
            .mul(borrowDuration)
            .div(yearInSeconds)
            .div(100); // 因为是百分比，所以最后除以100

        uint256 totalRepayAmount = detail.borrowAmount.add(interest); // 用户需要还的钱：本息合计

        // 3. 核心资产划转 (原子事务：一手交钱，一手交货)
        // 3.1 进：将借款人钱包里的“本息合计 (BUSD)”扣除，划转回当前池子
        SafeTransfer.safeTransferFrom(pool.borrowToken, msg.sender, address(this), totalRepayAmount);

        // 3.2 出：将借款人被锁定的“抵押物 (BTC)”，全额退还到他的钱包
        SafeTransfer.safeTransfer(pool.pledgeToken, msg.sender, detail.pledgeAmount);

        // 4. 更新数据库状态
        detail.hasRepaid = true; // 状态机扭转：这笔订单生命周期结束

        // 5. 抛出事件，通知 Go 后端更新该用户的还款记录
        emit Repay(poolId, msg.sender, detail.borrowAmount, interest, detail.pledgeAmount);
    }



    // ==========================================
    // 7. 风控核心：第三方触发的清算逻辑
    // ==========================================

    // 清算事件记录 (Go后端会监听这个，给借款人发“爆仓”短信/邮件)
    event Liquidate(
        uint256 indexed poolId,
        address indexed borrower,
        address indexed liquidator,
        uint256 repayAmount,
        uint256 rewardPledgeAmount
    );

    /**
     * @dev 触发清算
     * @param poolId 池子ID
     * @param borrower 即将暴雷的借款人地址
     */
    function liquidate(uint256 poolId, address borrower) public nonReentrant {
        Pool storage pool = pools[poolId];
        BorrowDetail storage detail = userBorrows[poolId][borrower];

        // 1. 业务前置校验 (防呆拦截)
        require(detail.borrowAmount > 0, "No borrow record"); // 该用户得有借款
        require(!detail.hasRepaid, "Already repaid");         // 已经还款的不能清算
        require(!detail.isLiquidated, "Already liquidated");  // 已经被别人清算过的不能再清算

        // 2. 核心风控：获取实时价格，判断是否“资不抵债”
        uint256 price = IBscPledgeOracle(oracle).getPrice(pool.pledgeToken, pool.borrowToken);
        uint256 pledgeValue = detail.pledgeAmount.mul(price); // 当前抵押物(BTC)的实时美元总价值

        // 计算清算红线金额 = 抵押物实时价值 * 清算率 (比如 85%)
        // 如果借款人的负债，超过了这个红线，说明抵押物快要兜不住底了，允许清算！
        uint256 maxSafeBorrow = pledgeValue.mul(liquidationRate).div(100);
        require(detail.borrowAmount > maxSafeBorrow, "Position is safe, not liquidatable yet");

        // 3. 计算清算人需要“代还”的金额 (本金 + 截至到期的全额利息)
        uint256 borrowDuration = pool.settleTime.sub(pool.endTime);
        uint256 interest = detail.borrowAmount
            .mul(pool.interestRate)
            .mul(borrowDuration)
            .div(365 days)
            .div(100);
        uint256 debtToRepay = detail.borrowAmount.add(interest);

        // 4. 核心资产划转 (原子操作：清算人替他还钱，拿走他的抵押物)
        // 4.1 进：从 msg.sender (发起清算的赏金猎人) 钱包里，扣除代还的 BUSD 到合约
        SafeTransfer.safeTransferFrom(pool.borrowToken, msg.sender, address(this), debtToRepay);

        // 4.2 出：把可怜的借款人压在这里的 BTC，全额发送给 msg.sender (清算人) 作为套利奖励！
        SafeTransfer.safeTransfer(pool.pledgeToken, msg.sender, detail.pledgeAmount);

        // 5. 更新状态机：该借贷订单宣告死亡
        detail.isLiquidated = true;

        // 6. 抛出爆仓事件
        emit Liquidate(poolId, borrower, msg.sender, debtToRepay, detail.pledgeAmount);
    }


    // ==========================================
    // 8. 闭环核心：储户到期提取本息
    // ==========================================

    // 提取事件
    event Claim(uint256 indexed poolId, address indexed user, uint256 amount);

    /**
     * @dev 储户（Lender）在池子到期后提取本金和利息
     * @param poolId 池子ID
     */
    function claim(uint256 poolId) public nonReentrant {
        Pool storage pool = pools[poolId];
        uint256 depositAmount = userDeposits[poolId][msg.sender];

        // 1. 业务前置校验
        require(block.timestamp >= pool.settleTime, "Pool is not settled yet"); // 必须等到池子到期日之后
        require(depositAmount > 0, "No deposit to claim"); // 该用户必须存过钱

        // 2. 核心数学计算：计算该储户应得的本息合计
        // 2.1 计算池子“总共”产生了多少利息 (注意：利息是由 borrowSupply 产生的)
        uint256 borrowDuration = pool.settleTime.sub(pool.endTime);
        uint256 totalInterest = pool.borrowSupply
            .mul(pool.interestRate)
            .mul(borrowDuration)
            .div(365 days)
            .div(100);

        // 2.2 计算当前储户按比例能分到多少利息
        // 个人利息 = 个人存款金额 * 池子总利息 / 池子总存款金额 (lendSupply)
        uint256 userInterest = depositAmount.mul(totalInterest).div(pool.lendSupply);

        // 2.3 计算总提款额 (本金 + 个人应得分红)
        uint256 totalClaimAmount = depositAmount.add(userInterest);

        // 3. 更新数据库状态
        // 【关键安全点】：必须在转账前将用户的余额清零！
        userDeposits[poolId][msg.sender] = 0;

        // 4. 核心资产划转：将 BUSD (本息) 从合约账上打给储户
        SafeTransfer.safeTransfer(pool.borrowToken, msg.sender, totalClaimAmount);

        // 5. 抛出结算提款事件，Go后端监听到后会把该用户的订单标记为“已结清”
        emit Claim(poolId, msg.sender, totalClaimAmount);
    }

}