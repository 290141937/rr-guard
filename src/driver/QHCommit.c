/*
 * QHCommit.c - 数据合并（基线提交）
 *
 * 目标：让"数据合并"只需要重启一次。
 *
 * 原理：
 *   保护期间，对已占用扇区的写入被重定向到空闲扇区，映射记录在
 *   OffsetHash（原始扇区 -> 目标扇区）中。用户点"数据合并"后，管理端
 *   调 IOCTL_QH_COMMIT_BASELINE，驱动在运行期把当前映射快照到非分页内存，
 *   然后重启。关机最后阶段（所有文件系统已 flush/卸载）驱动按快照把每个
 *   重定向扇区的内容写回原始位置，于是磁盘内容就等于本次会话的逻辑视图，
 *   下次开机即为新的还原基线。
 *
 * 为什么分两段（快照 + 关机写回）：
 *   1. 快照在运行期(PASSIVE_LEVEL)做，可以放心调用 RTL 通用表等例程；
 *   2. 关机最后阶段分页已关闭，不能访问分页内存/可分页代码，也不能分配内存，
 *      所以那时只做纯扇区读写（所有内存都在快照阶段预分配、全部非分页）。
 *
 * 链式重定向（易错点）：
 *   假设 K -> T 表示"逻辑扇区 K 的内容存放在物理扇区 T"。之后 NTFS 又
 *   分配了逻辑扇区 T 并写入，于是产生 T -> W。此时：
 *       逻辑 K 的内容 = 物理 T（K 当初写进去后 T 就被冻结了）
 *       逻辑 T 的内容 = 物理 W
 *   因此必须先把 K 写回（读物理 T），再写 T（读物理 W）。如果顺序反了，
 *   K 会读到已经被覆盖成"逻辑 T 内容"的物理 T，数据就串了。
 *   由于一个物理扇区最多只会被分配给一个逻辑扇区（分配时标记占用），
 *   这张图是一组互不相交的链：每条链只有一个"头"（不是任何人的目标），
 *   沿链头向后走即为正确顺序。本文件先把映射排序，再按链逐个前向写回。
 */

#include "QHEngineDefs.h"
#include "QHBitmap.h"

// 单卷最多允许的映射条目数（超出则放弃合并，保持保护状态不变，不会损坏数据）
// 每条约 24 字节 + 8 字节目标表；150 万条约 48MB 非分页内存
#define QH_COMMIT_MAX_ITEMS 1500000UL

// 链长度保护（正常远小于此值）
#define QH_COMMIT_MAX_CHAIN 4096UL

typedef struct _QH_COMMIT_ITEM
{
	UINT64 OrgSector;
	UINT64 TargetSector;
	ULONG  Done;
} QH_COMMIT_ITEM, *PQH_COMMIT_ITEM;

// ---- 原地堆排序（内核里没有 qsort，自己写一个，避免递归爆栈） ----

static VOID QHSiftDownItems(_Inout_ PQH_COMMIT_ITEM A, _In_ ULONG Root, _In_ ULONG Count)
{
	for (;;)
	{
		ULONG Child = Root * 2 + 1;
		QH_COMMIT_ITEM Tmp;

		if (Child >= Count)
			break;
		if (Child + 1 < Count && A[Child + 1].OrgSector > A[Child].OrgSector)
			Child++;
		if (A[Root].OrgSector >= A[Child].OrgSector)
			break;

		Tmp = A[Root];
		A[Root] = A[Child];
		A[Child] = Tmp;
		Root = Child;
	}
}

static VOID QHSortItems(_Inout_ PQH_COMMIT_ITEM A, _In_ ULONG Count)
{
	ULONG i;

	if (Count < 2)
		return;

	for (i = Count / 2; i > 0; i--)
		QHSiftDownItems(A, i - 1, Count);

	for (i = Count; i > 1; i--)
	{
		QH_COMMIT_ITEM Tmp = A[0];
		A[0] = A[i - 1];
		A[i - 1] = Tmp;
		QHSiftDownItems(A, 0, i - 1);
	}
}

static VOID QHSiftDownU64(_Inout_ PUINT64 A, _In_ ULONG Root, _In_ ULONG Count)
{
	for (;;)
	{
		ULONG Child = Root * 2 + 1;
		UINT64 Tmp;

		if (Child >= Count)
			break;
		if (Child + 1 < Count && A[Child + 1] > A[Child])
			Child++;
		if (A[Root] >= A[Child])
			break;

		Tmp = A[Root];
		A[Root] = A[Child];
		A[Child] = Tmp;
		Root = Child;
	}
}

static VOID QHSortU64(_Inout_ PUINT64 A, _In_ ULONG Count)
{
	ULONG i;

	if (Count < 2)
		return;

	for (i = Count / 2; i > 0; i--)
		QHSiftDownU64(A, i - 1, Count);

	for (i = Count; i > 1; i--)
	{
		UINT64 Tmp = A[0];
		A[0] = A[i - 1];
		A[i - 1] = Tmp;
		QHSiftDownU64(A, 0, i - 1);
	}
}

// ---- 二分查找 ----

static BOOLEAN QHFindItemByOrg(_In_ PQH_COMMIT_ITEM A, _In_ ULONG Count, _In_ UINT64 Key, _Out_ PULONG pIndex)
{
	ULONG Lo = 0;
	ULONG Hi = Count;

	while (Lo < Hi)
	{
		ULONG Mid = Lo + (Hi - Lo) / 2;
		if (A[Mid].OrgSector == Key)
		{
			*pIndex = Mid;
			return TRUE;
		}
		if (A[Mid].OrgSector < Key)
			Lo = Mid + 1;
		else
			Hi = Mid;
	}
	return FALSE;
}

static BOOLEAN QHContainsU64(_In_ PUINT64 A, _In_ ULONG Count, _In_ UINT64 Key)
{
	ULONG Lo = 0;
	ULONG Hi = Count;

	while (Lo < Hi)
	{
		ULONG Mid = Lo + (Hi - Lo) / 2;
		if (A[Mid] == Key)
			return TRUE;
		if (A[Mid] < Key)
			Lo = Mid + 1;
		else
			Hi = Mid;
	}
	return FALSE;
}

// ---- 快照 ----

VOID QHFreeCommitSnapshot(_In_ PDEVICE_OBJECT DeviceObject)
{
	PQH_DEVICE_EXTENSION DevExt;

	if (!DeviceObject)
		return;
	DevExt = (PQH_DEVICE_EXTENSION)DeviceObject->DeviceExtension;
	if (!DevExt)
		return;

	if (DevExt->CommitItems)
	{
		qhfree(DevExt->CommitItems);
		DevExt->CommitItems = NULL;
	}
	if (DevExt->CommitTargets)
	{
		qhfree(DevExt->CommitTargets);
		DevExt->CommitTargets = NULL;
	}
	if (DevExt->CommitBuffer)
	{
		qhfree(DevExt->CommitBuffer);
		DevExt->CommitBuffer = NULL;
	}
	DevExt->CommitCount = 0;
	DevExt->CommitBufferSize = 0;
}

// 在运行期(PASSIVE_LEVEL)把当前映射表复制到非分页内存。
// 之后即使映射表继续变化也不影响这份快照：已存在的映射 K->T 的目标扇区 T
// 始终是 K 的最新内容；快照之后才出现的新映射不会合并（保持原有的还原行为）。
NTSTATUS QHPrepareCommit(_In_ PDEVICE_OBJECT DeviceObject)
{
	PQH_DEVICE_EXTENSION DevExt;
	ULONG Count;
	ULONG i = 0;
	ULONG BytesPerSector;
	PQH_COMMIT_ITEM Items = NULL;
	PUINT64 Targets = NULL;
	PVOID Buffer = NULL;
	PVOID RestartKey;
	PQH_REDIRECT_PAIR Element;

	if (!DeviceObject)
		return STATUS_INVALID_PARAMETER;

	DevExt = (PQH_DEVICE_EXTENSION)DeviceObject->DeviceExtension;
	if (!DevExt || !DevExt->Initialized || !DevExt->OffsetHash || !DevExt->SectorBitmap)
		return STATUS_INVALID_DEVICE_STATE;

	BytesPerSector = DevExt->NtfsBootSector.BPB.BytesPerSector;
	if (BytesPerSector == 0)
		return STATUS_INVALID_DEVICE_STATE;

	Count = (ULONG)RtlNumberGenericTableElements(&DevExt->OffsetHash->Table);
	if (Count > QH_COMMIT_MAX_ITEMS)
		return STATUS_INSUFFICIENT_RESOURCES;

	if (Count > 0)
	{
		Items = (PQH_COMMIT_ITEM)qhalloc((SIZE_T)Count * sizeof(QH_COMMIT_ITEM));
		Targets = (PUINT64)qhalloc((SIZE_T)Count * sizeof(UINT64));
		if (!Items || !Targets)
			goto Fail;

		// 等仍在途的写完成，再枚举，保证快照与映射表一致
		ExAcquireFastMutex(&DevExt->OffsetHashMutex);
		RestartKey = NULL;
		while (i < Count)
		{
			Element = (PQH_REDIRECT_PAIR)RtlEnumerateGenericTableWithoutSplaying(
				&DevExt->OffsetHash->Table, &RestartKey);
			if (!Element)
				break;

			Items[i].OrgSector = Element->OrgSectorIndex;
			Items[i].TargetSector = Element->TargetSectorIndex;
			Items[i].Done = 0;
			Targets[i] = Element->TargetSectorIndex;
			i++;
		}
		ExReleaseFastMutex(&DevExt->OffsetHashMutex);
	}

	Buffer = qhalloc(BytesPerSector);
	if (!Buffer)
		goto Fail;

	// 用新快照替换旧快照
	QHFreeCommitSnapshot(DeviceObject);
	DevExt->CommitItems = Items;
	DevExt->CommitTargets = Targets;
	DevExt->CommitCount = i;
	DevExt->CommitBuffer = Buffer;
	DevExt->CommitBufferSize = BytesPerSector;
	return STATUS_SUCCESS;

Fail:
	if (Items)
		qhfree(Items);
	if (Targets)
		qhfree(Targets);
	if (Buffer)
		qhfree(Buffer);
	return STATUS_INSUFFICIENT_RESOURCES;
}

// ---- 关机阶段提交（只做扇区 I/O，不分配内存、不调用可分页例程） ----

NTSTATUS QHCommitVolume(_In_ PDEVICE_OBJECT DeviceObject)
{
	PQH_DEVICE_EXTENSION DevExt;
	NTSTATUS Status = STATUS_SUCCESS;
	ULONG BytesPerSector;
	ULONG Count;
	ULONG i;
	PQH_COMMIT_ITEM Items;
	PUINT64 Targets;
	PUCHAR Buffer;

	if (!DeviceObject)
		return STATUS_INVALID_PARAMETER;

	DevExt = (PQH_DEVICE_EXTENSION)DeviceObject->DeviceExtension;
	if (!DevExt)
		return STATUS_INVALID_DEVICE_STATE;

	Items = (PQH_COMMIT_ITEM)DevExt->CommitItems;
	Targets = (PUINT64)DevExt->CommitTargets;
	Buffer = (PUCHAR)DevExt->CommitBuffer;
	Count = DevExt->CommitCount;
	BytesPerSector = DevExt->CommitBufferSize;

	if (!Items || !Targets || !Buffer || Count == 0 || BytesPerSector == 0)
		return STATUS_SUCCESS;

	// 停止重定向：此后到达的写直接落原始位置（关机阶段不应再有文件写入）
	InterlockedExchange8((volatile CHAR*)&DevExt->Initialized, 0);

	QHSortItems(Items, Count);
	QHSortU64(Targets, Count);

	// 按链逐条前向写回：只有"不是任何人的目标"的节点才是链头
	for (i = 0; i < Count; i++)
	{
		UINT64 Cur;
		ULONG Guard = 0;

		if (Items[i].Done)
			continue;

		Cur = Items[i].OrgSector;
		if (QHContainsU64(Targets, Count, Cur))
			continue; // 链中段，等链头带过来

		while (Guard++ < QH_COMMIT_MAX_CHAIN)
		{
			ULONG Index;
			UINT64 Tgt;

			if (!QHFindItemByOrg(Items, Count, Cur, &Index))
				break;
			if (Items[Index].Done)
				break;

			Tgt = Items[Index].TargetSector;
			if (Tgt == Cur)
			{
				Items[Index].Done = 1;
				break;
			}

			// 先读源（此时源尚未被覆盖），再写回原始位置
			Status = QHReadVolumeData(DeviceObject, (LONGLONG)(Tgt * BytesPerSector),
				BytesPerSector, Buffer);
			if (!NT_SUCCESS(Status))
				break;

			Status = QHWriteVolumeData(DeviceObject, (LONGLONG)(Cur * BytesPerSector),
				BytesPerSector, Buffer);
			if (!NT_SUCCESS(Status))
				break;

			Items[Index].Done = 1;
			Cur = Tgt;
		}

		if (!NT_SUCCESS(Status))
			break;
	}

	return Status;
}

VOID QHCommitAllVolumes(VOID)
{
	PQH_DRIVER_EXTENSION DriverExt;
	PLIST_ENTRY Entry;

	if (!g_DriverObject)
		return;

	DriverExt = IoGetDriverObjectExtension(g_DriverObject, &g_DriverObject);
	if (!DriverExt)
		return;

	// 关机阶段不会有卷增删，无需加自旋锁
	Entry = DriverExt->DeviceObjectListHead.Flink;
	while (Entry != &DriverExt->DeviceObjectListHead)
	{
		PQH_DEVICE_LIST_NODE Node = CONTAINING_RECORD(Entry, QH_DEVICE_LIST_NODE, Entry);
		PQH_DEVICE_EXTENSION DevExt = (PQH_DEVICE_EXTENSION)Node->DeviceObject->DeviceExtension;

		if (DevExt && DevExt->CommitOnShutdown)
		{
			// 每个卷只提交一次
			InterlockedExchange(&DevExt->CommitOnShutdown, 0);
			QHCommitVolume(Node->DeviceObject);
			QHFreeCommitSnapshot(Node->DeviceObject);
		}

		Entry = Entry->Flink;
	}
}

NTSTATUS QHIrpDispatchShutdown(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp)
{
	PQH_DEVICE_EXTENSION DevExt = (PQH_DEVICE_EXTENSION)DeviceObject->DeviceExtension;

	if (DevExt && DevExt->LowerDeviceObject)
	{
		IoSkipCurrentIrpStackLocation(Irp);
		return IoCallDriver(DevExt->LowerDeviceObject, Irp);
	}

	// 通讯设备的关机回调：所有文件系统已 flush，执行数据合并
	QHCommitAllVolumes();
	return QHCompleteIrp(Irp, STATUS_SUCCESS, 0);
}
