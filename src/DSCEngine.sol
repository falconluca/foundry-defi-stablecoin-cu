// 合约布局:
// 版本
// 导入
// 错误
// 接口、库、合约
// 类型声明
// 状态变量
// 事件
// 修饰符
// 函数

// 函数布局:
// 构造函数
// receive 函数 (如果存在)
// fallback 函数 (如果存在)
// external
// public
// internal
// private
// internal & private view & pure 函数
// external & public view & pure 函数

// SPDX-License-Identifier: MIT

pragma solidity 0.8.19;

import { OracleLib, AggregatorV3Interface } from "./libraries/OracleLib.sol";
// 最新 Openzeppelin 合约中 ReentrancyGuard 的正确路径是
// "import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { DecentralizedStableCoin } from "./DecentralizedStableCoin.sol";

/*
 * @title DSCEngine - 去中心化稳定币引擎
 * @author Patrick Collins
 *
 * 该系统设计得尽可能精简，并使代币始终保持 1 代币 == $1 的锚定。
 * 这是一个具有以下属性的稳定币：
 * - 外部抵押 (Exogenously Collateralized)
 * - 美元锚定 (Dollar Pegged)
 * - 算法稳定 (Algorithmically Stable)
 *
 * 它类似于 DAI，但 DAI 没有治理、没有费用，并且只由 WETH 和 WBTC 支持。
 *
 * 我们的 DSC 系统应该始终保持"超额抵押"。在任何时候，所有抵押品的价值
 * 都不应低于所有 DSC 的美元支持价值。
 *
 * @notice 本合约是去中心化稳定币系统的核心。它处理所有铸造和赎回 DSC 的逻辑，
 * 以及存入和提取抵押品的逻辑。
 * @notice 本合约基于 MakerDAO DSS 系统
 */
contract DSCEngine is ReentrancyGuard {
    ///////////////////
    // 错误定义
    ///////////////////
    /// @notice 代币地址和价格源地址数量不匹配
    error DSCEngine__TokenAddressesAndPriceFeedAddressesAmountsDontMatch();
    /// @notice 金额必须大于零
    error DSCEngine__NeedsMoreThanZero();
    /// @notice 该代币不被允许
    error DSCEngine__TokenNotAllowed(address token);
    /// @notice 转账失败
    error DSCEngine__TransferFailed();
    /// @notice 健康因子被破坏（低于最小阈值）
    error DSCEngine__BreaksHealthFactor(uint256 healthFactorValue);
    /// @notice 铸造失败
    error DSCEngine__MintFailed();
    /// @notice 健康因子正常，无需清算
    error DSCEngine__HealthFactorOk();
    /// @notice 健康因子未改善
    error DSCEngine__HealthFactorNotImproved();

    ///////////////////
    // 类型声明
    ///////////////////
    using OracleLib for AggregatorV3Interface;

    ///////////////////
    // 状态变量
    ///////////////////
    /// @notice DSC 代币合约实例（不可变）
    DecentralizedStableCoin private immutable i_dsc;

    /// @notice 清算阈值 - 50%，意味着需要 200% 的超额抵押
    uint256 private constant LIQUIDATION_THRESHOLD = 50;
    /// @notice 清算奖励 - 10%，清算时可获得 10% 的折扣
    uint256 private constant LIQUIDATION_BONUS = 10;
    /// @notice 清算精度（用于百分比计算）
    uint256 private constant LIQUIDATION_PRECISION = 100;
    /// @notice 最小健康因子阈值（1e18 表示健康因子为 1）
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;
    /// @notice 计算精度
    uint256 private constant PRECISION = 1e18;
    /// @notice 额外的价格源精度（用于 Chainlink 8 位小数转 18 位）
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10;
    /// @notice Chainlink 价格源精度
    uint256 private constant FEED_PRECISION = 1e8;

    /// @dev 代币地址到价格源地址的映射
    mapping(address collateralToken => address priceFeed) private s_priceFeeds;

    /// @dev 用户存入的抵押品数量映射（用户 => 代币 => 数量）
    mapping(address user => mapping(address collateralToken => uint256 amount)) private s_collateralDeposited;

    /// @dev 用户铸造的 DSC 数量映射
    // 用户 -> DSC 债务
    mapping(address user => uint256 amount) private s_DSCMinted;

    /// @dev 抵押代币地址数组（如果我们确切知道有多少代币，可以设为不可变！）
    address[] private s_collateralTokens;

    ///////////////////
    // 事件定义
    ///////////////////
    /// @notice 抵押品存入事件
    event CollateralDeposited(address indexed user, address indexed token, uint256 indexed amount);
    /// @notice 抵押品赎回事件
    /// @dev 如果 redeemFrom != redeemTo，则表示被清算
    event CollateralRedeemed(address indexed redeemFrom, address indexed redeemTo, address token, uint256 amount);

    ///////////////////
    // 修饰符
    ///////////////////
    /// @notice 检查金额是否大于零
    modifier moreThanZero(uint256 amount) {
        if (amount == 0) {
            revert DSCEngine__NeedsMoreThanZero();
        }
        _;
    }

    /// @notice 检查代币是否被允许
    modifier isAllowedToken(address token) {
        if (s_priceFeeds[token] == address(0)) {
            revert DSCEngine__TokenNotAllowed(token);
        }
        _;
    }

    ///////////////////
    // 函数
    ///////////////////
    /// @notice 构造函数
    /// @param tokenAddresses 抵押代币地址数组
    /// @param priceFeedAddresses 对应的价格源地址数组
    /// @param dscAddress DSC 代币合约地址
    constructor(address[] memory tokenAddresses, address[] memory priceFeedAddresses, address dscAddress) {
        // 验证代币地址和价格源地址数量必须相等
        if (tokenAddresses.length != priceFeedAddresses.length) {
            revert DSCEngine__TokenAddressesAndPriceFeedAddressesAmountsDontMatch();
        }

        // 这些价格源将是 USD 交易对
        // 例如 ETH / USD 或 MKR / USD
        for (uint256 i = 0; i < tokenAddresses.length; i++) {
            s_priceFeeds[tokenAddresses[i]] = priceFeedAddresses[i];

            // 这个数组用于计算用户抵押品总价值，即 getAccountCollateralValue 方法
            s_collateralTokens.push(tokenAddresses[i]);
        }
        i_dsc = DecentralizedStableCoin(dscAddress);
    }

    ///////////////////
    // External 函数
    ///////////////////
    /// @notice 存入抵押品并铸造 DSC（一站式操作）
    /// @param tokenCollateralAddress 要存入的抵押品 ERC20 代币地址
    /// @param amountCollateral 要存入的抵押品数量
    /// @param amountDscToMint 要铸造的 DSC 数量
    function depositCollateralAndMintDsc(
        address tokenCollateralAddress,
        uint256 amountCollateral,
        uint256 amountDscToMint
    )
        external
    {
        depositCollateral(tokenCollateralAddress, amountCollateral);
        mintDsc(amountDscToMint);
    }

    /// @notice 赎回抵押品并销毁 DSC（一站式操作）
    /// @param tokenCollateralAddress 要赎回的抵押品 ERC20 代币地址
    /// @param amountCollateral 要赎回的抵押品数量
    /// @param amountDscToBurn 要销毁的 DSC 数量
    function redeemCollateralForDsc(
        address tokenCollateralAddress,
        uint256 amountCollateral,
        uint256 amountDscToBurn
    )
        external
        moreThanZero(amountCollateral)
        isAllowedToken(tokenCollateralAddress)
    {
        _burnDsc(amountDscToBurn, msg.sender, msg.sender);
        _redeemCollateral(tokenCollateralAddress, amountCollateral, msg.sender, msg.sender);
        _revertIfHealthFactorIsBroken(msg.sender);
    }

    /// @notice 赎回抵押品
    /// @param tokenCollateralAddress 要赎回的抵押品 ERC20 代币地址
    /// @param amountCollateral 要赎回的抵押品数量
    /// @notice 如果你已铸造 DSC，则必须先销毁 DSC 才能赎回抵押品
    function redeemCollateral(
        address tokenCollateralAddress,
        uint256 amountCollateral
    )
        external
        moreThanZero(amountCollateral)
        nonReentrant
        isAllowedToken(tokenCollateralAddress)
    {
        _redeemCollateral(tokenCollateralAddress, amountCollateral, msg.sender, msg.sender);
        _revertIfHealthFactorIsBroken(msg.sender);
    }

    /// @notice 销毁 DSC
    /// @param amount 要销毁的 DSC 数量
    /// @notice 小心！你会在这里销毁你的 DSC！确保你真的想这样做...
    /// @dev 如果您担心可能被清算，只想销毁 DSC 但保留抵押品，可以使用此函数
    function burnDsc(uint256 amount) external moreThanZero(amount) {
        _burnDsc(amount, msg.sender, msg.sender);

        _revertIfHealthFactorIsBroken(msg.sender); // 这个检查理论上不会触发...
    }

    /// @notice 清算不健康的仓位
    /// @param collateral 用于使协议恢复偿付能力的抵押品 ERC20 代币地址
    /// 这是你将从破产用户那里取走的抵押品
    /// 作为回报，你必须销毁你的 DSC 来偿还他们的债务，但不需要偿还你自己的
    /// @param user 破产的用户，其 _healthFactor 必须低于 MIN_HEALTH_FACTOR
    /// @param debtToCover 你想销毁的 DSC 数量，用于偿还用户的债务
    /// @notice 你可以部分清算用户
    /// @notice 你将获得 10% 的清算奖励
    /// @notice 此功能假设协议大约有 150% 的超额抵押才能正常工作
    /// @notice 一个已知的 bug 是，如果协议只有 100% 的抵押率，我们将无法清算任何人
    /// 例如，如果在任何人被清算之前抵押品价格暴跌
    function liquidate(
        address collateral,
        address user,
        uint256 debtToCover
    )
        external
        isAllowedToken(collateral)
        moreThanZero(debtToCover)
        nonReentrant
    {
        // 获取用户当前的健康因子
        uint256 startingUserHealthFactor = _healthFactor(user);
        // 如果健康因子正常，不能清算
        if (startingUserHealthFactor >= MIN_HEALTH_FACTOR) {
            revert DSCEngine__HealthFactorOk();
        }

        // 如果偿还 100 DSC，我们需要价值 $100 的抵押品
        uint256 tokenAmountFromDebtCovered = getTokenAmountFromUsd(collateral, debtToCover);
        // 并给予清算者 10% 的奖励
        // 所以我们给清算者价值 $110 的 WETH 用于偿还 100 DSC
        // 我们应该实现一个功能，在协议无偿付能力的情况下进行清算
        // 并将额外金额转入国库
        uint256 bonusCollateral = (tokenAmountFromDebtCovered * LIQUIDATION_BONUS) / LIQUIDATION_PRECISION;
        // 销毁等于 debtToCover 的 DSC
        // 根据销毁的数量计算出要收回的抵押品数量

        uint256 amountCollateral = tokenAmountFromDebtCovered + bonusCollateral;
        _redeemCollateral(collateral, amountCollateral, user, msg.sender);

        _burnDsc(debtToCover, user, msg.sender);

        // 检查清算后用户的健康因子
        uint256 endingUserHealthFactor = _healthFactor(user);
        // 这个条件理论上不应该触发，但以防万一
        if (endingUserHealthFactor <= startingUserHealthFactor) {
            revert DSCEngine__HealthFactorNotImproved();
        }
        _revertIfHealthFactorIsBroken(msg.sender);
    }

    ///////////////////
    // Public 函数
    ///////////////////
    /// @notice 铸造 DSC
    /// @param amountDscToMint 要铸造的 DSC 数量
    /// @notice 只有在有足够抵押品的情况下才能铸造 DSC
    function mintDsc(uint256 amountDscToMint) public moreThanZero(amountDscToMint) nonReentrant {
        // 1. 创建 DSC 债务/记账
        s_DSCMinted[msg.sender] += amountDscToMint;

        // 2. 检查健康因子
        _revertIfHealthFactorIsBroken(msg.sender);

        // 3. 将 DSC 转账给用户
        bool minted = i_dsc.mint(msg.sender, amountDscToMint);
        if (minted != true) {
            revert DSCEngine__MintFailed();
        }
    }

    /// @notice 存入抵押品
    /// @param tokenCollateralAddress 要存入的抵押品 ERC20 代币地址
    /// @param amountCollateral 要存入的抵押品数量
    function depositCollateral(
        address tokenCollateralAddress,
        uint256 amountCollateral
    )
        public
        moreThanZero(amountCollateral)
        nonReentrant
        isAllowedToken(tokenCollateralAddress)
    {
        // 1. 更新用户抵押品记录
        s_collateralDeposited[msg.sender][tokenCollateralAddress] += amountCollateral;

        // 2. 发出存入事件
        emit CollateralDeposited(msg.sender, tokenCollateralAddress, amountCollateral);

        // 3. 从用户转账到合约
        // 从 msg.sender 转账到 address(this) 的 amountCollateral 数量的 tokenCollateralAddress 代币
        /*
        注意：tokenCollateralAddress 和 amountCollateral 在这里就是比特币或者以太坊和对应的数量
        */
        bool success = IERC20(tokenCollateralAddress).transferFrom(msg.sender, address(this), amountCollateral);
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
    }

    ///////////////////
    // Private 函数
    ///////////////////
    /// @notice 内部赎回抵押品函数
    /// @param tokenCollateralAddress 要赎回的抵押品代币地址
    /// @param amountCollateral 要赎回的抵押品数量
    /// @param from 从哪个地址赎回
    /// @param to 赎回到哪个地址
    function _redeemCollateral(
        address tokenCollateralAddress,
        uint256 amountCollateral,
        address from,
        address to
    )
        private
    {
        // 1. 更新用户抵押品记录
        // 相减之后若为负数会自动回退，因为 uint256 不允许负数
        s_collateralDeposited[from][tokenCollateralAddress] -= amountCollateral;

        // 2. 发出赎回事件
        emit CollateralRedeemed(from, to, tokenCollateralAddress, amountCollateral);

        // 3. 将抵押品转给用户
        bool success = IERC20(tokenCollateralAddress).transfer(to, amountCollateral);
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
    }

    /// @notice 内部销毁 DSC 函数
    /// @param amountDscToBurn 要销毁的 DSC 数量
    /// @param onBehalfOf 代表谁销毁（债务从谁的账户减少）
    /// @param dscFrom DSC 从谁那里转来
    function _burnDsc(uint256 amountDscToBurn, address onBehalfOf, address dscFrom) private {
        // 减少用户的 DSC 债务
        s_DSCMinted[onBehalfOf] -= amountDscToBurn;

        // 从调用者转入 DSC 到本合约
        bool success = i_dsc.transferFrom(dscFrom, address(this), amountDscToBurn);
        // 这个条件理论上不可达
        if (!success) {
            revert DSCEngine__TransferFailed();
        }
        // 销毁 DSC
        i_dsc.burn(amountDscToBurn);
    }

    //////////////////////////////
    // Private & Internal View & Pure 函数
    //////////////////////////////

    /// @notice 获取账户信息
    /// @param user 用户地址
    /// @return totalDscMinted 用户铸造的 DSC 总量
    /// @return collateralValueInUsd 用户抵押品的美元价值
    function _getAccountInformation(address user)
        private
        view
        returns (uint256 totalDscMinted, uint256 collateralValueInUsd)
    {
        totalDscMinted = s_DSCMinted[user];

        // 抵押物涉及多个代币（例如比特币和以太币），因此我们需要遍历所有抵押代币并计算总价值
        collateralValueInUsd = getAccountCollateralValue(user);
    }

    /// @notice 计算用户的健康因子
    /// @param user 用户地址
    /// @return 健康因子（低于 MIN_HEALTH_FACTOR 表示可以被清算）
    function _healthFactor(address user) private view returns (uint256) {
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = _getAccountInformation(user);

        return _calculateHealthFactor(totalDscMinted, collateralValueInUsd);
    }

    /// @notice 获取代币的美元价值
    /// @param token 代币地址
    /// @param amount 代币数量
    /// @return 美元价值（以 18 位小数表示）
    function _getUsdValue(address token, uint256 amount) private view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[token]);
        (, int256 price,,,) = priceFeed.staleCheckLatestRoundData();
        // 1 ETH = 1000 USD
        // Chainlink 返回的值将是 1000 * 1e8
        // https://docs.chain.link/data-feeds/price-feeds/addresses?networkType=testnet&showDetails=true
        // 大多数 USD 交易对有 8 位小数，所以我们假设它们都是这样
        // 我们希望所有内容都以 WEI 表示，所以在末尾添加 10 个零

        // 美元价值 = (Chainlink价格 × 1e10) × 代币数量 / 1e18
        uint256 originPrice = uint256(price) * ADDITIONAL_FEED_PRECISION;
        uint256 usdValue = (originPrice * amount) / PRECISION; // 归一化到 18位
        return usdValue;
    }

    /// @notice 计算健康因子
    /// @param totalDscMinted 铸造的 DSC 总量
    /// @param collateralValueInUsd 抵押品的美元价值
    /// @return 健康因子
    /// @dev 健康因子 = (抵押品价值 * 清算阈值) / DSC 债务
    /// 公式：https://aave.com/help/borrowing/liquidations
    function _calculateHealthFactor(
        uint256 totalDscMinted,
        uint256 collateralValueInUsd
    )
        internal
        pure
        returns (uint256)
    {
        // 如果没有债务，健康因子为最大值
        if (totalDscMinted == 0) {
            return type(uint256).max;
        }

        // 根据清算阈值调整抵押品价值
        uint256 collateralAdjustedForThreshold = (collateralValueInUsd * LIQUIDATION_THRESHOLD) / LIQUIDATION_PRECISION; // 清算精度：解决百分比存储问题，Solidity没有小数

        // 计算健康因子
        return (collateralAdjustedForThreshold * PRECISION) / totalDscMinted; // 18位精度：解决小数精度问题
    }

    /// @notice 如果健康因子被破坏则回退
    /// @param user 用户地址
    function _revertIfHealthFactorIsBroken(address user) internal view {
        uint256 userHealthFactor = _healthFactor(user);
        if (userHealthFactor < MIN_HEALTH_FACTOR) {
            revert DSCEngine__BreaksHealthFactor(userHealthFactor);
        }
    }

    ////////////////////////////////////////////////////////////////////////////
    ////////////////////////////////////////////////////////////////////////////
    // External & Public View & Pure 函数
    ////////////////////////////////////////////////////////////////////////////
    ////////////////////////////////////////////////////////////////////////////

    /// @notice 计算健康因子（外部接口）
    /// @param totalDscMinted 铸造的 DSC 总量
    /// @param collateralValueInUsd 抵押品的美元价值
    /// @return 健康因子
    function calculateHealthFactor(
        uint256 totalDscMinted,
        uint256 collateralValueInUsd
    )
        external
        pure
        returns (uint256)
    {
        return _calculateHealthFactor(totalDscMinted, collateralValueInUsd);
    }

    /// @notice 获取账户信息（外部接口）
    /// @param user 用户地址
    /// @return totalDscMinted 用户铸造的 DSC 总量
    /// @return collateralValueInUsd 用户抵押品的美元价值
    function getAccountInformation(address user)
        external
        view
        returns (uint256 totalDscMinted, uint256 collateralValueInUsd)
    {
        return _getAccountInformation(user);
    }

    /// @notice 获取代币的美元价值（外部接口）
    /// @param token 代币地址
    /// @param amount 代币数量（以 WEI 为单位）
    /// @return 美元价值
    function getUsdValue(address token, uint256 amount) external view returns (uint256) {
        return _getUsdValue(token, amount);
    }

    /// @notice 获取用户的抵押品余额
    /// @param user 用户地址
    /// @param token 抵押代币地址
    /// @return 抵押品数量
    function getCollateralBalanceOfUser(address user, address token) external view returns (uint256) {
        return s_collateralDeposited[user][token];
    }

    /// @notice 获取用户所有抵押品的总美元价值
    /// @param user 用户地址
    /// @return totalCollateralValueInUsd 抵押品总美元价值
    function getAccountCollateralValue(address user) public view returns (uint256 totalCollateralValueInUsd) {
        // 遍历所有抵押代币，计算总价值
        for (uint256 index = 0; index < s_collateralTokens.length; index++) {
            address token = s_collateralTokens[index];
            uint256 amount = s_collateralDeposited[user][token];
            totalCollateralValueInUsd += _getUsdValue(token, amount);
        }
        return totalCollateralValueInUsd;
    }

    /// @notice 根据美元金额计算代币数量
    /// @param token 代币地址
    /// @param usdAmountInWei 美元金额（以 WEI 为单位）
    /// @return 代币数量
    function getTokenAmountFromUsd(address token, uint256 usdAmountInWei) public view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[token]);
        (, int256 price,,,) = priceFeed.staleCheckLatestRoundData();
        // $100e18 USD 债务
        // 1 ETH = 2000 USD
        // Chainlink 返回的值将是 2000 * 1e8
        // 大多数 USD 交易对有 8 位小数，所以我们假设它们都是这样
        return ((usdAmountInWei * PRECISION) / (uint256(price) * ADDITIONAL_FEED_PRECISION));
    }

    /// @notice 获取精度常量
    function getPrecision() external pure returns (uint256) {
        return PRECISION;
    }

    /// @notice 获取额外价格源精度常量
    function getAdditionalFeedPrecision() external pure returns (uint256) {
        return ADDITIONAL_FEED_PRECISION;
    }

    /// @notice 获取清算阈值
    function getLiquidationThreshold() external pure returns (uint256) {
        return LIQUIDATION_THRESHOLD;
    }

    /// @notice 获取清算奖励
    function getLiquidationBonus() external pure returns (uint256) {
        return LIQUIDATION_BONUS;
    }

    /// @notice 获取清算精度
    function getLiquidationPrecision() external pure returns (uint256) {
        return LIQUIDATION_PRECISION;
    }

    /// @notice 获取最小健康因子
    function getMinHealthFactor() external pure returns (uint256) {
        return MIN_HEALTH_FACTOR;
    }

    /// @notice 获取所有支持的抵押代币地址
    function getCollateralTokens() external view returns (address[] memory) {
        return s_collateralTokens;
    }

    /// @notice 获取 DSC 代币合约地址
    function getDsc() external view returns (address) {
        return address(i_dsc);
    }

    /// @notice 获取抵押代币的价格源地址
    /// @param token 抵押代币地址
    /// @return 价格源地址
    function getCollateralTokenPriceFeed(address token) external view returns (address) {
        return s_priceFeeds[token];
    }

    /// @notice 获取用户的健康因子（外部接口）
    /// @param user 用户地址
    /// @return 健康因子
    function getHealthFactor(address user) external view returns (uint256) {
        return _healthFactor(user);
    }
}
