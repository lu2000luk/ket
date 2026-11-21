import { createFileRoute, Link } from "@tanstack/react-router";
import {
  Accordion,
  AccordionItem,
  AccordionPanel,
  AccordionTrigger,
} from "@/components/ui/accordion";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPopup,
  DialogTitle,
  DialogTrigger,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { Progress } from "@/components/ui/progress";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Slider } from "@/components/ui/slider";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ToastProvider, toastManager } from "@/components/ui/toast";
import { Tooltip, TooltipPopup, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";

export const Route = createFileRoute("/spike/gallery")({ component: Gallery });

const envs = [
  { label: "development", value: "dev" },
  { label: "production", value: "prod" },
];

// S-UI3: one of each interactive coss ui / Base UI family. Popups are opened by the Playwright test.
function Gallery() {
  return (
    <ToastProvider>
      <TooltipProvider>
        <main className="mx-auto flex max-w-3xl flex-col gap-6 p-6">
          <h1 className="font-semibold text-2xl">Component gallery</h1>
          <Link to="/">Home</Link>
          <div className="flex flex-wrap items-center gap-2">
            <Button>Primary</Button>
            <Button variant="outline">Outline</Button>
            <Button variant="destructive-outline">Destructive</Button>
            <Badge>Badge</Badge>
          </div>
          <Alert>
            <AlertTitle>Heads up</AlertTitle>
            <AlertDescription>Alert body text.</AlertDescription>
          </Alert>
          <Field>
            <FieldLabel>Name</FieldLabel>
            <Input placeholder="Ada" />
          </Field>
          <Field>
            <FieldLabel>Notes</FieldLabel>
            <Textarea />
          </Field>
          <Select items={envs} defaultValue="dev">
            <SelectTrigger aria-label="Environment">
              <SelectValue />
            </SelectTrigger>
            <SelectPopup>
              {envs.map((e) => (
                <SelectItem key={e.value} value={e.value}>
                  {e.label}
                </SelectItem>
              ))}
            </SelectPopup>
          </Select>
          <div className="flex items-center gap-4">
            <Checkbox aria-label="Check" />
            <Switch aria-label="Toggle" />
          </div>
          <RadioGroup aria-label="Choice" defaultValue="a">
            <Radio value="a" aria-label="A" />
            <Radio value="b" aria-label="B" />
          </RadioGroup>
          <Slider getAriaLabel={() => "Volume"} defaultValue={30} />
          <Progress value={40} aria-label="Progress" />
          <Tabs defaultValue="one">
            <TabsList>
              <TabsTab value="one">One</TabsTab>
              <TabsTab value="two">Two</TabsTab>
            </TabsList>
            <TabsPanel value="one">First panel</TabsPanel>
            <TabsPanel value="two">Second panel</TabsPanel>
          </Tabs>
          <Accordion>
            <AccordionItem value="a">
              <AccordionTrigger>Section</AccordionTrigger>
              <AccordionPanel>Section body</AccordionPanel>
            </AccordionItem>
          </Accordion>
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>Event</TableHead>
                <TableHead>Count</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow>
                <TableCell>$pageview</TableCell>
                <TableCell>12</TableCell>
              </TableRow>
            </TableBody>
          </Table>
          <div className="flex flex-wrap gap-2">
            <Tooltip>
              <TooltipTrigger render={<Button variant="outline" />}>Tooltip</TooltipTrigger>
              <TooltipPopup>Tooltip text</TooltipPopup>
            </Tooltip>
            <Popover>
              <PopoverTrigger render={<Button variant="outline" />}>Popover</PopoverTrigger>
              <PopoverPopup>
                <PopoverTitle>Popover title</PopoverTitle>
              </PopoverPopup>
            </Popover>
            <Menu>
              <MenuTrigger render={<Button variant="outline" />}>Menu</MenuTrigger>
              <MenuPopup>
                <MenuItem>Item one</MenuItem>
                <MenuItem>Item two</MenuItem>
              </MenuPopup>
            </Menu>
            <Dialog>
              <DialogTrigger render={<Button variant="outline" />}>Dialog</DialogTrigger>
              <DialogPopup>
                <DialogHeader>
                  <DialogTitle>Dialog title</DialogTitle>
                  <DialogDescription>Dialog description.</DialogDescription>
                </DialogHeader>
                <DialogFooter>
                  <DialogClose render={<Button variant="outline" />}>Close</DialogClose>
                </DialogFooter>
              </DialogPopup>
            </Dialog>
            <Button variant="outline" onClick={() => toastManager.add({ title: "Saved" })}>
              Toast
            </Button>
          </div>
        </main>
      </TooltipProvider>
    </ToastProvider>
  );
}
